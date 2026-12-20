import SwiftUI

/// A search field that sits above the tab bar, within thumb reach. The owner holds its focus, so tapping or scrolling
/// the content can put the keyboard away; `glass` lets the field morph from a glass button in the same namespace.
struct BottomField<Accessory: View>: View {
    @Binding var text: String
    let prompt: String
    var focus: FocusState<Bool>.Binding
    var focusOnAppear = false
    var showsClear = true
    var glass: (id: String, namespace: Namespace.ID)?
    let onSubmit: () -> Void
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .focused(focus)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onSubmit {
                    focus.wrappedValue = false
                    onSubmit()
                }
                .padding(.leading, 4)
            if showsClear && !text.isEmpty {
                Button {
                    text = ""
                    focus.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
            accessory()
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .frame(height: 50)
        .glassEffect(.regular.interactive(), in: Capsule())
        .modifier(GlassID(glass: glass))
        .onAppear {
            if focusOnAppear, text.isEmpty { focus.wrappedValue = true }
        }
    }
}

/// Ties a glass shape to a morph namespace when one is given.
struct GlassID: ViewModifier {
    let glass: (id: String, namespace: Namespace.ID)?

    func body(content: Content) -> some View {
        if let glass {
            content.glassEffectID(glass.id, in: glass.namespace)
        } else {
            content
        }
    }
}
