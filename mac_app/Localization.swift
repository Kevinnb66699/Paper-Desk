import Foundation

enum AppLanguage {
    static let code = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true ? "zh-Hans" : "en"
}

func tr(_ chinese: @autoclosure () -> String, _ english: @autoclosure () -> String) -> String {
    AppLanguage.code == "zh-Hans" ? chinese() : english()
}
