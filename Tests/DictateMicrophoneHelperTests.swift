import Foundation

@main
private enum DictateMicrophoneHelperTests {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("microphone-transport-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("fake-helper")
        let marker = directory.appendingPathComponent("first-launch")
        let script = """
        #!/usr/bin/env python3
        import sys,struct,time,pathlib
        marker=pathlib.Path(\(String(reflecting: marker.path)))
        slow=not marker.exists()
        marker.touch()
        def send(kind,payload=b''):
            sys.stdout.buffer.write(kind+struct.pack('<I',len(payload))+payload)
            sys.stdout.buffer.flush()
        for command in sys.stdin:
            if command.strip()=='start':
                if slow: time.sleep(5)
                send(b'F',struct.pack('<d',48000)+b'Test microphone')
            elif command.strip()=='stop': send(b'S')
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let helper = DictateMicrophoneHelper(executableURL: executable)
        let pending = Task { try await helper.start(DictateMicrophoneHelper.Session()) }
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(FileManager.default.fileExists(atPath: marker.path))
        let cancelledAt = Date()
        pending.cancel()
        do {
            _ = try await pending.value
            preconditionFailure("cancelled startup must not return a recording")
        } catch is CancellationError {}
        precondition(Date().timeIntervalSince(cancelledAt) < 1, "cancellation must not wait for the three-second timeout")
        // Repeated quick attempts must launch a healthy replacement rather
        // than fall back, reuse an unresponsive process or leak an old timeout.
        for _ in 0..<7 {
            let started = try await helper.start(DictateMicrophoneHelper.Session())
            precondition(started.sampleRate == 48_000 && started.deviceName == "Test microphone")
            await helper.stop()
        }
        print("Microphone helper cancellation and repeated-start tests passed")
    }
}
