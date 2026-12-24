// ProjectOS for macOS - entry point
import AppKit

@main enum Start {
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        if arguments.count >= 2 && (arguments[1] == "copy" || arguments[1] == "move") {
            exit(runCommandLine(arguments))
        }
        if arguments.count >= 2 && arguments[1] == "ask" { exit(runAsk(arguments)) }
        if arguments.count >= 2 && arguments[1] == "find" { exit(runFind(arguments)) }
        if arguments.count >= 2 && arguments[1] == "speech-status" { print(Dictation.report()); exit(0) }
        if arguments.count >= 2 && arguments[1] == "transcribe-file" {
            Task { exit(await runTranscribeFile(arguments)) }
            RunLoop.main.run()
        }
        let application = NSApplication.shared
        let controller = AppController()
        if arguments.count >= 3 && arguments[1] == "--ui-test" {
            uiTest = true
            // The scripted test keeps its own shortcut list, never the real one
            ProjectStore.shared.use(file: arguments[2] + "/projects.json")
            // The same for the folder search: its own folders, nothing saved, its own history
            FolderIndex.shared.rootsForTest = [arguments[2] + "/find"]
            FolderIndex.shared.saveFolder = nil
            if let own = UserDefaults(suiteName: "projectos.uitest") { SearchHistory.store = own }
            SearchHistory.clear()
            controller.testScript = UITest(root: arguments[2])
        }
        application.delegate = controller
        application.setActivationPolicy(uiTest ? .accessory : .regular)
        withExtendedLifetime(controller) { application.run() }
    }
}
