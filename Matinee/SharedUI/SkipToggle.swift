import SwiftUI

/// One SponsorBlock category's switch, stored under `sponsorblock.<id>` as `SponsorBlock.enabledCategories` reads it.
struct SkipToggle: View {
    let title: String
    @AppStorage private var isOn: Bool

    init(id: String, title: String, defaultOn: Bool) {
        self.title = title
        _isOn = AppStorage(wrappedValue: defaultOn, "sponsorblock.\(id)")
    }

    var body: some View { Toggle(title, isOn: $isOn) }
}
