import Foundation

@main
private enum SuperDefaultsMigrationTests {
    static func main() {
        freshInstallGetsTheNewDefaults()
        earlierInstallKeepsWhatItHad()
        print("Super defaults migration tests passed")
    }

    private static func freshInstallGetsTheNewDefaults() {
        let (defaults, domain) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }
        SuperDefaultsMigration.run(defaults, domain: domain)
        let stored = defaults.persistentDomain(forName: domain) ?? [:]
        expect(Set(stored.keys) == [SuperDefaultsMigration.versionKey], "a fresh install pins nothing")
    }

    private static func earlierInstallKeepsWhatItHad() {
        let (defaults, domain) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(false, forKey: "miniBrowserEnabled")
        defaults.set(false, forKey: "purePasteEnabled")
        SuperDefaultsMigration.run(defaults, domain: domain)
        expect(defaults.object(forKey: "quickChatEnabled") as? Bool == true, "unchanged switch keeps its old default")
        expect(defaults.string(forKey: "super.dictate.provider") == "assemblyai", "old transcription provider kept")
        expect(defaults.object(forKey: "purePasteEnabled") as? Bool == false, "a setting the user changed stays")

        // Only once: later changes aren't undone.
        defaults.set(false, forKey: "quickChatEnabled")
        SuperDefaultsMigration.run(defaults, domain: domain)
        expect(defaults.object(forKey: "quickChatEnabled") as? Bool == false, "runs only once")
    }

    private static func makeDefaults() -> (UserDefaults, String) {
        let domain = "org.super.defaults-migration-tests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: domain)!, domain)
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }
}
