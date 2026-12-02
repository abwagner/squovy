import BackgroundTasks

@MainActor
enum OfflineRefreshScheduler {
    static let identifier = "tech.swagner.tentacle.offline.refresh"
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            Task { @MainActor in
                schedule()
                let operation = Task { @MainActor in
                    await AppModel.shared.offlineSync.sync(force: true)
                    task.setTaskCompleted(success: !Task.isCancelled)
                }
                task.expirationHandler = { operation.cancel() }
            }
        }
    }
    static func schedule() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        guard !AppModel.shared.downloads.collections.isEmpty else { return }
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        // Background refresh may be disabled or unavailable; foreground discovery still works.
        try? BGTaskScheduler.shared.submit(request)
    }
}
