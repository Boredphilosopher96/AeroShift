import Foundation

// todo refactor. showMessageInGui in common code looks weird
func showMessageInGui(filenameIfConsoleApp: String, title: String, message: String) {
    let titleAndMessage = "##### \(title) #####\n\n" + message
    if isCli {
        print(titleAndMessage)
    } else {
        let cachesDir = URL(filePath: "/tmp/io.github.boredphilosopher96.aeroshift/")
        // Don't die here. The function is called from 'die'
        try? FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        let file = cachesDir.appending(component: filenameIfConsoleApp)
        do {
            try (titleAndMessage + "\n").write(to: file, atomically: true, encoding: .utf8)
        } catch {
            eprint(titleAndMessage)
            return
        }

        file.absoluteURL.open(with: URL(filePath: "/System/Applications/Utilities/Console.app"))
    }
}
