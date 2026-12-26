import json
import os
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

BIN = Path(__file__).resolve().parent.parent / "bin"
HELPER = BIN / "_cage-container-record"
LIB = BIN / "_cage-lib.sh"

PAUSE = 0.02
DEADLINE = 10

# The sample record of DESIGN.md.
RECORD = json.loads("""
{
  "version": 1,
  "wrapperPid": 48211,
  "wrapperStartTicks": 1234567,
  "containerId": "0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0",
  "cgroupPath": "/user.slice/user-1000.slice/user@1000.service/agentcage.slice/libpod-0f1e2d3c4b5a69788796a5b4c3d2e1f00f1e2d3c4b5a69788796a5b4c3d2e1f0.scope"
}
""")
PID = RECORD["wrapperPid"]
START_TICKS = RECORD["wrapperStartTicks"]
CONTAINER_ID = RECORD["containerId"]
CGROUP_PATH = RECORD["cgroupPath"]
INSPECT = f"container inspect --format {{{{.State.CgroupPath}}}} {CONTAINER_ID}"
ANSWER = f"echo {shlex.quote(CGROUP_PATH)}"


def stat_line(pid, start_ticks):
    # Fields 3 to 21 differ from each other, so that a miscount shows.
    fields = ["S", *map(str, range(4, 22)), str(start_ticks), "23", "24"]
    return f"{pid} ((pod) man)) {' '.join(fields)}\n"


def real_start_ticks(pid):
    line = Path(f"/proc/{pid}/stat").read_text()
    return int(line.rsplit(")", 1)[1].split()[19])


def processes():
    """Yield (pid, arguments) of every process whose command line can be read."""
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        try:
            cmdline = Path(f"/proc/{entry}/cmdline").read_bytes()
        except OSError:
            continue
        if cmdline:
            yield int(entry), cmdline.decode(errors="replace").split("\0")[:-1]


def is_running(pid):
    try:
        line = Path(f"/proc/{pid}/stat").read_text()
    except OSError:
        return False
    return line.rsplit(")", 1)[1].split()[0] != "Z"


class ContainerRecordTestCase(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        # Registered before any process starts, so it runs after all their cleanups.
        self.addCleanup(self.assert_no_process_left)

        self.runtime = self.root / "runtime"
        self.directory = self.runtime / "agent-cage"
        self.home = self.root / "home"
        self.standin = self.root / "standin"
        self.tools = self.root / "tools"
        for path in (self.runtime, self.home, self.standin, self.tools):
            path.mkdir()

        # Only these tools are on the PATH of child processes: the real podman
        # cannot be reached even if the stand-in were broken.
        for tool in ("bash", "basename", "dirname", "mkdir", "rm", "setsid", "sleep"):
            (self.tools / tool).symlink_to(shutil.which(tool))
        (self.tools / "python3").symlink_to(sys.executable)

        self.podman_log = self.root / "podman.log"
        self.stray_log = self.root / "strays.log"
        self.set_podman(ANSWER)

        self.env = {
            "PATH": f"{self.standin}:{self.tools}",
            "HOME": str(self.home),
            "XDG_RUNTIME_DIR": str(self.runtime),
        }

    def write_script(self, path, body):
        path.write_text(f"#!/bin/sh\n{body}\n")
        path.chmod(0o755)

    def set_podman(self, body):
        log = shlex.quote(str(self.podman_log))
        self.write_script(self.standin / "podman", f'echo "$0 $*" >>{log}\n{body}')

    def podman_calls(self):
        if not self.podman_log.exists():
            return []
        return self.podman_log.read_text().splitlines()

    def assert_only_exact_inspects(self):
        calls = self.podman_calls()
        self.assertTrue(calls, "the stand-in podman was not called")
        self.assertEqual(set(calls), {f"{self.standin / 'podman'} {INSPECT}"})

    def stray_pids(self):
        if not self.stray_log.exists():
            return []
        return [int(pid) for pid in self.stray_log.read_text().split()]

    def assert_no_process_left(self):
        def left():
            found = {pid for pid in self.stray_pids() if is_running(pid)}
            for pid, arguments in processes():
                if any(str(self.root) in argument for argument in arguments):
                    found.add(pid)
            return found

        try:
            self.wait_until(lambda: not left(), "processes to end")
        except AssertionError:
            remaining = left()
            for pid in remaining:
                os.kill(pid, signal.SIGKILL)
            self.fail(f"processes left behind: {remaining}")

    def wait_until(self, condition, what):
        deadline = time.monotonic() + DEADLINE
        while not (result := condition()):
            if time.monotonic() > deadline:
                self.fail(f"timed out waiting for {what}")
            time.sleep(0.01)
        return result

    def settle(self):
        """Give a polling process several rounds in which to (wrongly) act."""
        time.sleep(PAUSE * 10)

    def start(self, arguments, **options):
        process = subprocess.Popen(arguments, env=self.env, **options)
        self.addCleanup(self.end, process)
        return process

    def end(self, process):
        if process.poll() is None:
            process.kill()
        process.wait()
        for pipe in (process.stdout, process.stderr):
            if pipe:
                pipe.close()

    def read_record(self, pid=PID):
        try:
            return json.loads((self.directory / f"container-{pid}.json").read_bytes())
        except (FileNotFoundError, ValueError):
            return None

    def wait_for_record(self, pid=PID):
        return self.wait_until(lambda: self.read_record(pid), "the record")


class HelperTest(ContainerRecordTestCase):
    def setUp(self):
        super().setUp()
        self.directory.mkdir()
        self.proc = self.root / "proc"
        (self.proc / str(PID)).mkdir(parents=True)
        self.set_stat(START_TICKS)
        self.record = self.directory / f"container-{PID}.json"
        self.cid = self.directory / f"container-{PID}.cid"

    def set_stat(self, start_ticks):
        new = self.root / "stat.new"
        new.write_text(stat_line(PID, start_ticks))
        os.replace(new, self.proc / str(PID) / "stat")

    def end_wrapper(self):
        # A rename, so the helper never sees a directory without its stat file.
        os.rename(self.proc / str(PID), self.root / "ended")

    def start_helper(self, pid=PID, proc=None, call_timeout=5, give_up_after=10):
        return self.start(
            [
                sys.executable,
                str(HELPER),
                str(self.directory),
                str(pid),
                f"--pause={PAUSE}",
                f"--call-timeout={call_timeout}",
                f"--give-up-after={give_up_after}",
                f"--proc={proc or self.proc}",
            ],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def assert_ended_quietly(self, helper):
        output, errors = helper.communicate(timeout=DEADLINE)
        self.assertEqual((helper.returncode, output, errors), (0, b"", b""))

    def files(self):
        return sorted(os.listdir(self.directory))

    def test_writes_the_record_of_the_sample(self):
        self.cid.write_text(CONTAINER_ID + "\n")
        helper = self.start_helper()

        self.assertEqual(self.wait_for_record(), RECORD)
        self.assertEqual(stat.S_IMODE(self.record.stat().st_mode), 0o600)
        self.assertLessEqual(self.record.stat().st_size, 4096)
        self.end_wrapper()
        self.assert_ended_quietly(helper)
        self.assertEqual(len(self.podman_calls()), 1)
        self.assert_only_exact_inspects()

    def test_follows_a_real_process(self):
        wrapper = self.start([str(self.tools / "sleep"), "60"])
        cid = self.directory / f"container-{wrapper.pid}.cid"
        cid.write_text(CONTAINER_ID)
        helper = self.start_helper(pid=wrapper.pid, proc="/proc")

        record = self.wait_for_record(wrapper.pid)
        self.assertEqual(record["wrapperStartTicks"], real_start_ticks(wrapper.pid))
        self.end(wrapper)
        self.assert_ended_quietly(helper)
        self.assertEqual(self.files(), [])
        self.assert_only_exact_inspects()

    def test_replaces_the_record_by_rename(self):
        self.record.write_text("old")
        os.link(self.record, self.directory / "link")
        self.cid.write_text(CONTAINER_ID)
        helper = self.start_helper()

        self.assertEqual(self.wait_for_record(), RECORD)
        self.assertEqual((self.directory / "link").read_text(), "old")
        self.assertEqual(self.files(), sorted(["link", self.cid.name, self.record.name]))
        self.end_wrapper()
        self.assert_ended_quietly(helper)
        self.assert_only_exact_inspects()

    def test_waits_for_a_cid_file_that_never_appears(self):
        helper = self.start_helper()
        self.settle()

        self.assertIsNone(helper.poll())
        self.end_wrapper()
        self.assert_ended_quietly(helper)
        self.assertEqual(self.files(), [])
        self.assertEqual(self.podman_calls(), [])

    def test_waits_until_the_id_is_whole(self):
        self.cid.write_text("")
        helper = self.start_helper()
        for partial in ("", CONTAINER_ID[:1], CONTAINER_ID[:63]):
            self.cid.write_text(partial)
            self.settle()
            self.assertIsNone(helper.poll())
            self.assertEqual(self.podman_calls(), [])
        self.cid.write_text(CONTAINER_ID)

        self.assertEqual(self.wait_for_record(), RECORD)
        self.end_wrapper()
        self.assert_ended_quietly(helper)
        self.assertEqual(self.files(), [])
        self.assert_only_exact_inspects()

    def test_accepts_a_cid_file_that_podman_already_removed(self):
        self.cid.write_text(CONTAINER_ID)
        helper = self.start_helper()
        self.wait_for_record()

        self.cid.unlink()
        self.end_wrapper()
        self.assert_ended_quietly(helper)
        self.assertEqual(self.files(), [])
        self.assert_only_exact_inspects()

    def test_asks_again_after_an_empty_path(self):
        asked = shlex.quote(str(self.root / "asked"))
        self.set_podman(f"if [ -e {asked} ]; then {ANSWER}; else : >{asked}; echo; fi")
        self.cid.write_text(CONTAINER_ID)
        helper = self.start_helper()

        self.assertEqual(self.wait_for_record(), RECORD)
        self.end_wrapper()
        self.assert_ended_quietly(helper)
        self.assertEqual(len(self.podman_calls()), 2)
        self.assert_only_exact_inspects()

    def assert_gives_up(self, podman, call_timeout=5):
        give_up_after = 0.8
        self.set_podman(podman)
        self.cid.write_text(CONTAINER_ID)
        helper = self.start_helper(
            call_timeout=call_timeout, give_up_after=give_up_after
        )
        self.wait_until(self.podman_calls, "a podman call")
        time.sleep(give_up_after + PAUSE * 10)
        calls = len(self.podman_calls())
        self.wait_until(
            lambda: not any(is_running(pid) for pid in self.stray_pids()),
            "the stand-in's processes to end",
        )
        self.settle()

        self.assertEqual(len(self.podman_calls()), calls)
        self.assertGreater(calls, 1)
        self.assertIsNone(helper.poll(), "the helper did not wait for the wrapper")
        self.end_wrapper()
        self.assert_ended_quietly(helper)
        self.assertEqual(self.files(), [])
        self.assert_only_exact_inspects()

    def test_gives_up_when_podman_fails(self):
        self.assert_gives_up(f"{ANSWER}\nexit 1")

    def test_gives_up_when_podman_hangs_with_a_child_holding_the_pipe(self):
        strays = shlex.quote(str(self.stray_log))
        sleep = shlex.quote(str(self.tools / "sleep"))
        self.assert_gives_up(
            f"{sleep} 60 &\necho $$ $! >>{strays}\nwait", call_timeout=0.2
        )
        self.assertTrue(self.stray_pids())

    def test_gives_up_when_the_path_stays_empty(self):
        self.assert_gives_up("echo")

    def assert_rejects_the_id(self, text):
        self.cid.write_text(text)
        helper = self.start_helper()
        self.settle()

        self.assertIsNone(helper.poll(), "the helper did not wait for the wrapper")
        self.end_wrapper()
        self.assert_ended_quietly(helper)
        self.assertEqual(self.files(), [])
        self.assertEqual(self.podman_calls(), [])

    def test_rejects_an_id_that_is_not_lowercase_hexadecimal(self):
        self.assert_rejects_the_id("A" * 64)

    def test_rejects_an_id_that_is_too_long(self):
        self.assert_rejects_the_id("a" * 65)

    def test_keeps_the_cid_file_when_the_pid_is_in_use_again(self):
        self.cid.write_text(CONTAINER_ID)
        helper = self.start_helper()
        self.wait_for_record()

        self.set_stat(START_TICKS + 1)
        self.assert_ended_quietly(helper)
        self.assertEqual(self.files(), [self.cid.name])
        self.assert_only_exact_inspects()

    def test_keeps_the_record_of_a_newer_wrapper(self):
        self.cid.write_text(CONTAINER_ID)
        helper = self.start_helper()
        self.wait_for_record()

        newer = {**RECORD, "wrapperStartTicks": START_TICKS + 1}
        self.record.write_text(json.dumps(newer))
        self.set_stat(START_TICKS + 1)
        self.assert_ended_quietly(helper)
        self.assertEqual(self.read_record(), newer)
        self.assert_only_exact_inspects()


class LaunchTest(ContainerRecordTestCase):
    """Runs the wrapper function in a stand-in wrapper that execs, as with podman."""

    def start_wrapper(self, preamble=""):
        output = self.root / "arguments"
        script = self.root / "wrapper.sh"
        script.write_text(
            "set -euo pipefail\n"
            f"{preamble}\n"
            f"source {shlex.quote(str(LIB))}\n"
            "args=()\n"
            'if cidfile="$(_cage_container_record_launch)"; then\n'
            '  args+=(--cidfile "$cidfile")\n'
            "fi\n"
            'for arg in "${args[@]}"; do echo "$arg"; done\n'
            "echo END\n"
            "exec sleep 60\n"
        )
        with output.open("wb") as stdout:
            wrapper = self.start(
                [str(self.tools / "bash"), str(script)],
                stdin=subprocess.DEVNULL,
                stdout=stdout,
            )
        # Cleanups run in reverse order: the wrapper is ended and collected first,
        # which lets the helper end by itself.
        self.addCleanup(self.end_helpers)
        self.addCleanup(self.end, wrapper)

        def finished():
            self.assertIsNone(wrapper.poll(), "the wrapper script failed")
            lines = output.read_text().splitlines()
            return lines if lines[-1:] == ["END"] else None

        arguments = self.wait_until(finished, "the wrapper script")[:-1]
        return wrapper, arguments

    def helpers(self):
        return [
            pid
            for pid, arguments in processes()
            if str(self.directory) in arguments
        ]

    def end_helpers(self):
        try:
            self.wait_until(lambda: not self.helpers(), "the helper to end")
        except AssertionError:
            for pid in self.helpers():
                os.kill(pid, signal.SIGKILL)
            raise

    def assert_launches(self, wrapper, arguments):
        cid = self.directory / f"container-{wrapper.pid}.cid"
        self.assertEqual(arguments, ["--cidfile", str(cid)])
        self.assertTrue(self.helpers(), "no helper was started")
        cid.write_text(CONTAINER_ID)

        record = self.wait_for_record(wrapper.pid)
        expected = {
            **RECORD,
            "wrapperPid": wrapper.pid,
            "wrapperStartTicks": real_start_ticks(wrapper.pid),
        }
        self.assertEqual(record, expected)
        self.end(wrapper)
        self.wait_until(lambda: not self.helpers(), "the helper to end")
        self.assertEqual(os.listdir(self.directory), [])
        self.assert_only_exact_inspects()

    def test_adds_the_cidfile_and_writes_the_record(self):
        self.assert_launches(*self.start_wrapper())
        self.assertEqual(stat.S_IMODE(self.directory.stat().st_mode), 0o700)

    def test_removes_leftovers_before_the_helper_starts(self):
        seen = self.root / "seen-by-setsid"
        setsid = self.tools / "setsid"
        setsid.unlink()
        self.write_script(
            setsid,
            f"for file in {shlex.quote(str(self.directory))}/container-*; do\n"
            f'  [ -e "$file" ] && echo "$file" >>{shlex.quote(str(seen))}\n'
            "done\n"
            f': >>{shlex.quote(str(self.root / "setsid-ran"))}\n'
            f'exec {shlex.quote(shutil.which("setsid"))} "$@"',
        )
        self.directory.mkdir()
        leftovers = "\n".join(
            f'echo {"b" * 64} >"$XDG_RUNTIME_DIR/agent-cage/container-$$.{suffix}"'
            for suffix in ("json", "cid")
        )

        wrapper, arguments = self.start_wrapper(leftovers)

        self.assertTrue((self.root / "setsid-ran").exists())
        self.assertFalse(seen.exists())
        self.assertEqual(os.listdir(self.directory), [])
        self.assert_launches(wrapper, arguments)

    def assert_launches_without_record(self, preamble=""):
        wrapper, arguments = self.start_wrapper(preamble)
        self.assertEqual(arguments, [])
        self.assertEqual(self.helpers(), [])
        for _, command in processes():
            if str(HELPER) in command:
                self.assertNotEqual(command[-1], str(wrapper.pid))
        self.assertEqual(self.podman_calls(), [])

    def test_switched_off(self):
        self.env["CAGE_CONTAINER_RECORD"] = "0"
        self.assert_launches_without_record()
        self.assertFalse(self.directory.exists())

    def test_no_runtime_directory_variable(self):
        del self.env["XDG_RUNTIME_DIR"]
        self.assert_launches_without_record()

    def test_missing_runtime_directory(self):
        self.env["XDG_RUNTIME_DIR"] = str(self.root / "missing")
        self.assert_launches_without_record()
        self.assertFalse((self.root / "missing").exists())

    def test_record_directory_is_a_file(self):
        self.directory.write_text("")
        self.assert_launches_without_record()

    @unittest.skipIf(os.geteuid() == 0, "root can write to any directory")
    def test_record_directory_is_not_writable(self):
        self.directory.mkdir(mode=0o500)
        self.addCleanup(self.directory.chmod, 0o700)
        self.assert_launches_without_record()

    def test_cid_leftover_cannot_be_removed(self):
        self.directory.mkdir()
        self.assert_launches_without_record(
            'mkdir "$XDG_RUNTIME_DIR/agent-cage/container-$$.cid"'
        )

    def test_no_python(self):
        (self.tools / "python3").unlink()
        self.assert_launches_without_record()


if __name__ == "__main__":
    unittest.main()
