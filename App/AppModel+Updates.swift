import Foundation

@MainActor
extension AppModel {
    static func makeAppUpdateModel(isMock: Bool) -> AppUpdateModel {
        AppUpdateModel(isMock: isMock)
    }

    func startAppUpdate() {
        appUpdate.handleAppStartup()
    }

    func terminateAppUpdate() {
        appUpdate.prepareForTermination()
    }
}
