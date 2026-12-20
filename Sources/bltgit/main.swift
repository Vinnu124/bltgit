import Foundation
import BltGitKit

// CoreBluetooth delivers its callbacks on the main RunLoop, so the process must
// keep that RunLoop turning for the whole of a session. The work therefore runs
// in a main-actor Task and the RunLoop is started below; the Task calls `exit`
// when it is done rather than returning into nothing.
//
// `Command` conformers are @MainActor-isolated, which is why parsing happens in
// here too.
Task { @MainActor in
    let command: Command
    do {
        command = try CommandParser.parse(arguments: CommandLine.arguments)
    } catch {
        // Usage problems go to stderr, so `bltgit ... | something` does not get
        // an error message mixed into its input.
        FileHandle.standardError.write(Data("\(describe(error))\n\n".utf8))
        print(CommandParser.helpText)
        exit(ExitCode.usage)
    }

    do {
        try await command.run()
        // `serve` never returns; anything else is finished once `run` comes back.
        if !command.isLongRunning {
            exit(ExitCode.success)
        }
    } catch {
        // The original code exited 1 for every failure, and several commands
        // reported failure by printing a message and returning normally — so a
        // script could not tell "pulled nothing" from "device not found".
        FileHandle.standardError.write(Data("\(describe(error))\n".utf8))
        exit(ExitCode.of(error))
    }
}

RunLoop.main.run()
