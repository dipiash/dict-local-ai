from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[2]
SOURCES = ROOT / "Sources"
MAC = SOURCES / "DictLocalAI"


def swift_sources(directory):
    for path in directory.rglob("*.swift"):
        yield path, path.read_text(encoding="utf-8")


class ArchitectureContracts(unittest.TestCase):
    def test_swiftpm_domain_application_and_storage_dependencies(self):
        manifest = (ROOT / "Package.swift").read_text()
        self.assertIn('.target(name: "DictCore")', manifest)
        self.assertIn('.target(name: "DictApplication", dependencies: ["DictCore"])', manifest)
        self.assertRegex(
            manifest,
            r'name: "DictStorage", dependencies: \["CSQLite", "DictCore", "DictApplication"\]',
        )
        allowed = {
            "DictCore": {"Foundation", "Synchronization"},
            "DictApplication": {"DictCore", "Foundation", "Synchronization"},
            "DictStorage": {"CSQLite", "DictCore", "DictApplication", "Foundation"},
        }
        for target, modules in allowed.items():
            for path, source in swift_sources(SOURCES / target):
                imports = set(re.findall(r"(?m)^\s*import\s+(\w+)", source))
                # The bounded session writer uses exclusive, no-follow POSIX file creation.
                permitted = modules | {"Darwin", "Glibc"} if path.name == "BoundedSessionLog.swift" else modules
                self.assertLessEqual(imports, permitted, str(path))

    def test_meeting_audio_reaches_the_pipeline_only_through_the_route(self):

        for path, source in swift_sources(MAC):
            if path.name == "MeetingAudioRoute.swift":
                continue
            self.assertNotRegex(source, r"\bpipeline\.append\(samples", str(path))
        for name in ("Features/Meetings/MeetingSession.swift", "Platform/Audio/MeetingFileReplay.swift"):
            self.assertIn("MeetingAudioRoute(", (MAC / name).read_text(), name)

        cli = (MAC / "App/RecognitionCLI.swift").read_text()
        self.assertIn("MeetingFileReplay.run(", cli)
        self.assertIn("MeetingTracks.make(", cli)
        self.assertIn("MeetingTracks.make(", (MAC / "Features/Meetings/MeetingSession.swift").read_text())

    def test_voice_storage_is_wired_into_the_app_only_through_the_people_service(self):

        pattern = (r"\b(?:PeopleStore|PeopleDirectory|VoiceDataCoordinator|VoiceKeyProvider|"
                   r"InMemoryVoiceKeyProvider|VoiceKeyScope|speaker_assignments|purge_log)\b")

        allowed = {"AESGCMVoiceSampleSealer.swift", "PeopleService.swift", "LoginKeychainVoiceKeyProvider.swift",
                   "HistoryReidentification.swift"}
        for path, source in swift_sources(MAC):
            if path.name in allowed:
                continue
            self.assertNotRegex(source, pattern, str(path))

    def test_people_screen_is_a_settings_tab_and_not_a_workspace_section(self):

        router = (SOURCES / "DictCore/Navigation/AppRouter.swift").read_text()
        match = re.search(r"enum WorkspaceSection[^{]*\{\s*((?:case [^\n]+\n\s*)+)", router)
        self.assertIsNotNone(match)
        cases = set(re.findall(r"\w+", match.group(1).replace("case", " ")))
        self.assertEqual(cases, {"dictation", "files", "meeting", "history", "settings", "about"})
        views = (MAC / "App/WorkspaceView.swift").read_text()
        self.assertIn("case .people:\n          PeopleView(\n            model: controller.people, sampleImport: controller.sampleImport,", views)
        self.assertNotIn("People", (MAC / "App/App.swift").read_text())

    def test_people_folder_is_not_created_at_start_or_by_reading(self):

        services = (MAC / "App/AppServices.swift").read_text()
        self.assertNotIn("VoiceDataCoordinator", services)
        self.assertNotIn("people()", services)
        service = (MAC / "Platform/Storage/PeopleService.swift").read_text()
        live = service[service.index("static func live()"):service.index("private func coordinator()")]
        for token in ("createDirectory", "prepare(", "PeopleStore(", ".people()", "createPerson",
                      "VoiceDataCoordinator(", "existingPeople", "load()", "coordinator()"):
            self.assertNotIn(token, live, f"live() must only build the service: {token}")
        load = service[service.index("  func load() throws -> [PersonEntry] {"):service.index("  func create(name: String, isSelf: Bool) throws {")]

        self.assertLess(load.index("unfinishedPurges"), load.index("existingPeople()"))
        self.assertNotIn("coordinator.people()", load)
        self.assertNotIn("createPerson", load)

    def test_application_workflows_depend_on_ports_and_domain_only(self):
        application = SOURCES / "DictApplication"
        workflows = {
            "DictationWorkflow", "DictationCompletion", "FileTranscriptionWorkflow",
            "MeetingWorkflow", "ModelSetup", "RecordingHistory",
        }
        for path, source in swift_sources(application):
            other_workflows = workflows - {path.stem}
            if path.stem == "DictationWorkflow":
                # The completion value carries the finished transcript and delivery policy.
                other_workflows.remove("DictationCompletion")
            for name in other_workflows:
                self.assertNotRegex(source, rf"\b{name}\b", str(path))

    def test_features_resolve_effects_through_application_ports(self):
        concrete = (
            "RecordingDatabase", "RecordingStore", "MeetingJournal", "RecognitionService",
            "MeetingRecognitionPipeline", "HuggingFaceModels", "UserDefaults",
        )
        for path, source in swift_sources(MAC / "Features"):
            for name in concrete:
                self.assertNotRegex(source, rf"\b{name}\b", str(path))

    def test_outbound_adapters_do_not_depend_on_scene_controllers(self):
        for path, source in swift_sources(MAC / "Platform"):
            self.assertNotRegex(
                source,
                r"\b(?:AppServices|AppDelegate|DictationSession|FileTranscriptionSession|"
                r"MeetingSession|HistoryStore|WorkspaceView|Preferences)\b",
                str(path),
            )

    def test_composition_does_not_delegate_writes_to_history_ui(self):
        source = (MAC / "App" / "AppServices.swift").read_text()
        self.assertNotRegex(source, r"\bhistory\.(?:append|appendFile|prune|saveDraft)\b(?!\()")
        self.assertIn("writer: { try RecordingDatabase.require() }", source)
