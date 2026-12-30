import argparse
import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parents[1] / "tools"))
import check
import rented_run


class FakeProcess:
    outcomes = {}
    launched = []

    def __init__(self, command, cwd=None, stdout=None, stderr=None, stdin=None, env=None, start_new_session=False):
        self.command = command
        name = Path(stdout.name).stem
        FakeProcess.launched.append(name)
        self.code = FakeProcess.outcomes.get(name, 0)
        outputs = {"--summary": None, "--out": None}
        for i, part in enumerate(command[:-1]):
            if part in outputs:
                outputs[part] = Path(command[i + 1])
        if outputs["--out"] is not None:
            outputs["--out"].mkdir(parents=True, exist_ok=True)
            (outputs["--out"] / "comparison.json").write_text("{}")

    def wait(self, timeout=None):
        return self.code

    def poll(self):
        return self.code


def arguments(folder, profile="full", **changes):
    folder = Path(folder)
    server = folder / "eski"
    if not server.exists():
        server.write_text("server")
        server.chmod(0o755)
    expected = folder / "expected.json"
    if not expected.exists():
        expected.write_text('{"categories": []}\n')
    for name in ("capture.py", "observed.json"):
        if not (folder / name).exists():
            (folder / name).write_text(name)
    values = dict(profile=profile, port_base=17840, steps=None, capture=folder / "capture.py",
                  observed=folder / "observed.json", expected=expected, modern_python=Path("/bin/true"),
                  llama_python=Path("/bin/true"), server=server)
    values.update(changes)
    return argparse.Namespace(**values)


class Steps(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.root = Path(self.folder.name)
        FakeProcess.outcomes, FakeProcess.launched = {}, []
        self.patches = [mock.patch.object(check.subprocess, "Popen", FakeProcess),
                        mock.patch.object(check, "reference_server", lambda port, folder: contextlib.nullcontext())]
        for patch in self.patches:
            patch.start()

    def tearDown(self):
        for patch in self.patches:
            patch.stop()
        self.folder.cleanup()

    def run_full(self, name, profile="full", resume=None, **changes):
        out = self.root / name
        out.mkdir()
        run = check.Run(arguments(self.root, profile, **changes), out)
        run.server_hash = check.sha256(run.binary)
        if resume:
            run.resume_from(resume)
        with contextlib.redirect_stdout(io.StringIO()):
            run.full() if profile == "full" else run.light()
        run.save(int(any(row.get("exit_code") for row in run.rows)))
        return run, json.loads((out / "summary.json").read_text())

    def test_the_run_requires_exactly_the_steps_the_full_profile_emits(self):
        run, summary = self.run_full("names")
        emitted = [row["step"] for row in summary["steps"]]
        self.assertEqual(emitted, rented_run.required_functional_steps("full"))
        self.assertEqual(emitted, check.profile_steps("full", True))
        self.assertEqual(summary["planned"], emitted)
        for row in summary["steps"]:
            row["exit_code"] = 0
        summary["complete"] = True
        verifier = rented_run.Run.verify_functional
        self.assertIs(verifier(None, summary, "full", {"eski": summary["server_sha256"]}), True)
        renamed = json.loads(json.dumps(summary))
        renamed["steps"][-1]["step"] = "search_pipeline-reference"
        self.assertIsNot(verifier(None, renamed, "full", {"eski": summary["server_sha256"]}), True)
        missing = json.loads(json.dumps(summary))
        del missing["steps"][3]
        self.assertIsNot(verifier(None, missing, "full", {"eski": summary["server_sha256"]}), True)

    def test_documentation_receives_the_binary_under_test(self):
        run, summary = self.run_full("documentation")
        row = next(row for row in summary["steps"] if row["step"] == "documentation")
        self.assertEqual(row["command"][-2:], ["--server-binary", str(self.root / "eski")])

    def test_resume_reuses_passed_steps_and_reruns_the_failed_one(self):
        FakeProcess.outcomes = {"vectorset-off": 1, "owners-user": 1}
        first, summary = self.run_full("first")
        self.assertFalse(summary["complete"])
        FakeProcess.outcomes, FakeProcess.launched = {}, []
        second, summary = self.run_full("second", resume=first.out)
        self.assertIn("owners-user", FakeProcess.launched)
        self.assertIn("vectorset-off", FakeProcess.launched)
        self.assertNotIn("smoke-off", FakeProcess.launched)
        reused = {row["step"] for row in summary["steps"] if row.get("reused_from")}
        self.assertIn("smoke-off", reused)
        self.assertTrue((second.out / "smoke-off.log").is_file())

    def test_a_changed_expected_file_reruns_only_the_capture_step(self):
        first, summary = self.run_full("first", steps=["search-smoke", "search-capture"])
        self.assertTrue(summary["complete"] is False and len(summary["steps"]) == 2)
        changed = self.root / "expected-2.json"
        changed.write_text('{"categories": [] }\n')
        FakeProcess.launched = []
        second, summary = self.run_full("second", resume=first.out, steps=["search-smoke", "search-capture"], expected=changed)
        self.assertEqual(FakeProcess.launched, ["search-capture"])
        self.assertEqual([row["step"] for row in summary["steps"] if row.get("reused_from")], ["search-smoke"])

    def test_a_different_server_reuses_nothing(self):
        first, summary = self.run_full("first", profile="light")
        (self.root / "eski").write_text("another build")
        FakeProcess.launched = []
        second, summary = self.run_full("second", profile="light", resume=first.out)
        self.assertEqual(FakeProcess.launched, ["search-runner-tests", "search-smoke"])

    def test_the_package_groups_cover_every_item_and_a_failed_one_reruns_alone(self):
        run, summary = self.run_full("groups")
        rows = {row["step"]: row["command"] for row in summary["steps"]
                if row["step"].startswith("packages") and not row["step"].endswith("-threads") or row["step"] == "fuzz-parsers"}
        self.assertEqual(list(rows), [name for name, group, seconds in check.PACKAGE_GROUPS + check.SANITIZER_GROUPS] + ["fuzz-parsers"])
        groups = {command[command.index("--group") + 1] for command in rows.values()}
        self.patches[0].stop()
        try:
            listing = check.subprocess.run(["bash", str(check.relative("test/run_packages.sh")), "--list"], capture_output=True,
                                           text=True, check=True).stdout.split("\n")
        finally:
            self.patches[0].start()
        self.assertEqual({line.split()[0] for line in listing if line}, groups)
        FakeProcess.outcomes, FakeProcess.launched = {"packages-drivers": 1}, []
        first, summary = self.run_full("first")
        FakeProcess.outcomes, FakeProcess.launched = {}, []
        self.run_full("second", resume=first.out)
        self.assertIn("packages-drivers", FakeProcess.launched)
        self.assertFalse({"packages-debug", "packages-sanitizer", "packages-release"} & set(FakeProcess.launched))

    def test_the_threaded_pass_repeats_the_suites_with_workers_after_every_other_step(self):
        run = check.Run(arguments(self.root), self.root / "dry", dry=True)
        run.full()
        names = [row["step"] for row in run.rows]
        self.assertEqual(names, check.profile_steps("full", True))
        threaded = [name for name in names if name.endswith("-threads")]
        self.assertEqual(threaded, ["conformance-threads", "vectorset-threads", "scripting-threads", "smoke-threads",
                                    "vector-replies-threads", *(mode + "-threads" for mode in check.MODES),
                                    "search-smoke-threads", "search-capture-threads", "packages-drivers-threads"])
        first = names.index(threaded[0])
        self.assertEqual(names[first:first + len(threaded)], threaded)
        self.assertGreater(first, names.index("search-pipeline-reference"))
        for name in threaded:
            base = name.removesuffix("-threads")
            self.assertTrue(base in names or base + "-off" in names, name)
        commands = {row["step"]: row["command"] for row in run.rows}
        for name in threaded:
            if name != "smoke-threads":
                at = commands[name].index("--keyspace-threads")
                self.assertEqual(commands[name][at:at + 4], list(check.THREADS))
        for name in names[:first]:
            self.assertNotIn("--keyspace-threads", commands[name])
            self.assertNotIn("--compute-threads", commands[name])
        for mode in check.MODES:
            command = commands[mode + "-threads"]
            for runner in ("conformance", "scripting", "vectorset"):
                at = command.index("--%s-reference" % runner)
                self.assertEqual(command[at + 1:at + 3], [str(run.out / ("%s-threads.json" % runner)), runner])
            self.assertEqual([part for part in commands[mode] if part not in check.THREADS],
                             [part.replace(mode + "-threads", mode).replace("-threads.json", "-off.json")
                              for part in command if part not in check.THREADS])
        conformance = commands["conformance-threads"]
        self.assertEqual(conformance[conformance.index("--baseline") + 1], str(check.relative("test/conformance/baseline-redis.json")))
        self.assertNotIn("-threads", " ".join(check.profile_steps("light", True)))
        run, summary = self.run_full("environment")
        rows = {row["step"]: row for row in summary["steps"]}
        self.assertEqual({key: rows["smoke-threads"]["environment"][key] for key in check.THREAD_ENVIRONMENT}, check.THREAD_ENVIRONMENT)
        self.assertFalse(set(rows["smoke-off"]["environment"]) & set(check.THREAD_ENVIRONMENT))

    def test_a_failed_threaded_step_reruns_alone(self):
        FakeProcess.outcomes = {"owners-user-threads": 1}
        first, summary = self.run_full("first")
        self.assertFalse(summary["complete"])
        FakeProcess.outcomes, FakeProcess.launched = {}, []
        second, summary = self.run_full("second", resume=first.out)
        self.assertIn("owners-user-threads", FakeProcess.launched)
        for name in ("smoke-threads", "vector-replies-threads", "labelled-threads", "owners-shared-threads",
                     "search-capture-threads", "packages-drivers-threads", "smoke-off", "owners-user"):
            self.assertNotIn(name, FakeProcess.launched)

    def test_the_threaded_package_run_gives_every_listed_driver_its_options(self):
        self.patches[0].stop()
        try:
            listing = check.subprocess.run(["bash", str(check.relative("test/run_packages.sh")), "--group", "drivers",
                                            *check.THREADS, "--list"], capture_output=True, text=True, check=True).stdout
            everything = check.subprocess.run(["bash", str(check.relative("test/run_packages.sh")), "--list"],
                                              capture_output=True, text=True, check=True).stdout
        finally:
            self.patches[0].start()
        rows = [line.split() for line in listing.splitlines() if line]
        self.assertTrue(rows)
        drivers = {line.split()[1] for line in everything.splitlines() if line.startswith("drivers ")}
        for row in rows:
            group, name, arguments = row[0], row[1], row[2:]
            self.assertEqual(group, "drivers")
            self.assertIn(name, drivers)
            self.assertNotIn("0", [arguments[i + 1] for i, part in enumerate(arguments) if part.endswith("-threads")])
            source = check.relative(name.split(":", 1)[1]).read_text()
            for option in ("--keyspace-threads", "--compute-threads"):
                if "add_argument('%s'" % option in source or 'add_argument("%s"' % option in source:
                    self.assertEqual(arguments[arguments.index(option) + 1], "2")
        names = {row[1] for row in rows}
        for name in names:
            label, path = name.split(":", 1)
            twins = {other for other in drivers if other.endswith(":" + path) and other != name}
            self.assertFalse(twins & names, name)

    def test_the_sanitizer_steps_end_the_profile_and_cover_every_driver_that_starts_a_server(self):
        names = check.profile_steps("full", True)
        self.assertEqual(names[-3:-1], [name for name, group, seconds in check.SANITIZER_GROUPS])
        self.assertEqual(names[-4], "search-generated-reference")
        run = check.Run(arguments(self.root), self.root / "dry", dry=True)
        run.full()
        commands = {row["step"]: row["command"] for row in run.rows}
        for name, group, seconds in check.SANITIZER_GROUPS:
            self.assertEqual(commands[name][1:], ["--group", group])
        self.patches[0].stop()
        try:
            listing = check.subprocess.run(["bash", str(check.relative("test/run_packages.sh")), "--list"], capture_output=True,
                                           text=True, check=True).stdout
            source = check.relative("test/run_packages.sh").read_text()
        finally:
            self.patches[0].start()
        rows = [line.split() for line in listing.splitlines() if line]
        drivers = {name for group, name in rows if group == "drivers"}
        for suffix, group in (("-address", "drivers-address"), ("-thread", "drivers-thread")):
            items = {name for row_group, name in rows if row_group == group}
            self.assertTrue(items)
            wanted = set()
            for name in drivers:
                label, path = name.split(":", 1)
                declared = [line for line in source.splitlines() if 'script_item "%s" "%s"' % (label, path) in line]
                if label == "server" or any("--server" in line for line in declared):
                    wanted.add(label + suffix + ":" + path)
            self.assertEqual(items, wanted)
        self.assertIn("kill-matrix:test/compatibility/kill_matrix.py", drivers)
        self.assertIn("expiry-log-bytes-sealed:test/compatibility/expiry_log_bytes.py", drivers)

    def test_the_fuzz_step_ends_the_profile_and_scales_every_budget(self):
        self.assertEqual(check.profile_steps("full", True)[-1], "fuzz-parsers")
        for scale in (1, 20):
            run = check.Run(arguments(self.root, fuzz_scale=scale), self.root / ("dry-%d" % scale), dry=True)
            run.full()
            row = run.rows[-1]
            self.assertEqual(row["step"], "fuzz-parsers")
            self.assertEqual(row["command"][1:], ["--group", "fuzz"])
            self.assertEqual(row["timeout"], 3600 * scale)
        self.patches[0].stop()
        try:
            listing = check.subprocess.run(["bash", str(check.relative("test/run_packages.sh")), "--list"], capture_output=True,
                                           text=True, check=True).stdout
        finally:
            self.patches[0].start()
        fuzz = sorted(line.split()[1] for line in listing.splitlines() if line.startswith("fuzz "))
        self.assertEqual(len(fuzz), 12)
        self.assertIn("query:test/fuzz/fuzz.py", fuzz)
        self.assertIn("wire-restore:test/fuzz/wire.py", fuzz)

    def test_a_step_that_leaves_a_data_file_in_the_tree_root_fails_and_the_file_moves_out(self):
        root = self.root / "checkout"
        root.mkdir()
        (root / "dump.rdb").write_text("before")
        made = {"smoke-off": ["appendonlydir"], "search-smoke": ["temp-123.rdb"]}

        class Littering(FakeProcess):
            def __init__(self, command, **options):
                super().__init__(command, **options)
                for item in made.get(Path(options["stdout"].name).stem, []):
                    target = root / item
                    target.mkdir() if "." not in item else target.write_text("left")

        with mock.patch.object(check.Run, "root", root), mock.patch.object(check.subprocess, "Popen", Littering):
            run, summary = self.run_full("litter")
        rows = {row["step"]: row for row in summary["steps"]}
        self.assertEqual(rows["smoke-off"]["exit_code"], 2)
        self.assertEqual(rows["smoke-off"]["left_in_root"], ["appendonlydir"])
        self.assertEqual(rows["search-smoke"]["left_in_root"], ["temp-123.rdb"])
        self.assertTrue((run.out / "smoke-off-left-in-root" / "appendonlydir").is_dir())
        self.assertFalse((root / "appendonlydir").exists())
        self.assertEqual((root / "dump.rdb").read_text(), "before")
        self.assertEqual(rows["documentation"]["exit_code"], 0)
        self.assertNotIn("left_in_root", rows["documentation"])

    def test_selected_steps_must_exist(self):
        self.assertIn("search-capture", check.profile_steps("full", True))
        self.assertNotIn("json-commands", check.profile_steps("full", True))


if __name__ == "__main__":
    unittest.main()
