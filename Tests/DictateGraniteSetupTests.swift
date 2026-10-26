import Foundation

/// No app preferences, credentials, model weights, or network access.
@main
private enum DictateGraniteSetupTests {
    @MainActor
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("setup.sh")
        let acknowledgement = directory.appendingPathComponent("stage-received")
        try #"""
        printf '%s' '{"stage":"Downloading '
        printf '%s\n' '15%"}'
        # Do not finish until the app receives this short, fragmented update.
        for _ in {1..100}; do
            if [[ -f "$1/stage-received" ]]; then
                printf '%s\n' '{"stage":"Setting up model"}'
                exit 0
            fi
            sleep 0.02
        done
        echo 'setup progress was buffered until exit' >&2
        exit 1
        """#.write(to: script, atomically: true, encoding: .utf8)
        var stages: [String] = []
        try await DictateGraniteSetup.install(script: script, directory: directory) { stage in
            stages.append(stage)
            if stages.count == 1 {
                precondition(FileManager.default.createFile(atPath: acknowledgement.path, contents: Data()))
            }
        }
        precondition(stages == ["Downloading 15%", "Setting up model"], "setup stages were delayed or reordered")
        print("Granite setup progress test passed (live delivery and stage ordering)")
    }
}
