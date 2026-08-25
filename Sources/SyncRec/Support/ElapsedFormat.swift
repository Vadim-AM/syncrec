import Foundation

extension TimeInterval {
    /// «MM:SS» для таймера записи. Одна реализация на приложение: раньше
    /// одинаковый `%02d:%02d` жил и в меню-баре, и в панели.
    var asElapsedClock: String {
        let total = Int(self)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
