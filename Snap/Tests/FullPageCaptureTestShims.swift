// Stands in for the app's logging in the stitcher tests.
nonisolated enum SnapLog {
    enum Category { case capture }
    static func debug(_ category: Category, _ message: String) {}
}
