import SwiftUI

struct DetailView: View {
    let store: Store
    @State private var likes = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(store.selected.map { "Selected: \(store.notes[$0])" } ?? "Nothing selected")
                .font(.title2)
            Button("Like") { likes += 1 }
            Text("Likes: \(likes)")
        }
        .padding(24)
        .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
