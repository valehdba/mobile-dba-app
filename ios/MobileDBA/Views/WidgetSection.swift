import SwiftUI
import WidgetKit

/// Settings > Widget (F19): one privacy switch. The widget itself is added from the home screen (long press > + > MobileDBA).
struct WidgetSection: View {
    @EnvironmentObject var settings: Settings
    @State private var showNames = WidgetPublisher.showNames()

    var body: some View {
        if WidgetStore.url() != nil {      // a build without the widget (free Apple team) has no App Group: nothing to set
        Section {
            Toggle("Show database names in the widget", isOn: Binding(get: { showNames }, set: { on in
                showNames = on
                UserDefaults.standard.set(on, forKey: WidgetPublisher.showNamesKey)
                var snap = WidgetStore.read()
                snap.showNames = on                         // applies at once, without a new check
                if WidgetStore.write(snap) { WidgetCenter.shared.reloadTimelines(ofKind: WidgetStore.kind) }
            }))
            .accessibilityIdentifier("widgetNamesToggle")
        } header: { Text("Widget") } footer: {
            Text("Add it from the home screen: touch and hold, tap +, choose MobileDBA. It shows the status dots of all your databases or of one group, as of the app's last check, and it never connects to a database itself. A widget on the home screen can be seen without Face ID: switch names off to show \"Database 1, 2 ...\" instead.")
        }
        }
    }
}
