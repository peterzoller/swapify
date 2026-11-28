import SwiftUI

struct ContentView: View {
    @State private var taps = 0

    var body: some View {
        VStack(spacing: 12) {
            Text("Hello from the Mac")
            Button("Tap") { taps += 1 }
            Text("Taps: \(taps)")
        }
        .padding(40)
    }
}
