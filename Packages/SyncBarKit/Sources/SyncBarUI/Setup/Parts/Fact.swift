import SwiftUI

/// One thing worth knowing: a symbol, a few bold words if they help, a sentence, and sometimes a control.
struct Fact<Icon: View, Accessory: View>: View {
    var title: LocalizedStringKey?
    var text: Text?
    @ViewBuilder var icon: Icon
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: title == nil ? .firstTextBaseline : .center, spacing: 14) {
            icon.frame(width: 36).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                if let title { Text(title).font(.headline) }
                if let text { text.foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            accessory
        }
    }
}

extension Fact where Icon == FactSymbol, Accessory == EmptyView {
    init(symbol: String, style: some ShapeStyle, title: LocalizedStringKey? = nil, text: LocalizedStringKey) {
        self.init(title: title, text: Text(text)) { FactSymbol(name: symbol, style: AnyShapeStyle(style), isLarge: title != nil) } accessory: { EmptyView() }
    }
}

extension Fact where Accessory == EmptyView {
    init(title: LocalizedStringKey, text: LocalizedStringKey, @ViewBuilder icon: () -> Icon) {
        self.init(title: title, text: Text(text), icon: icon) { EmptyView() }
    }
}

extension Fact where Icon == FactSymbol {
    init(symbol: String, style: some ShapeStyle, title: LocalizedStringKey, @ViewBuilder accessory: () -> Accessory) {
        self.init(title: title, icon: { FactSymbol(name: symbol, style: AnyShapeStyle(style), isLarge: true) }, accessory: accessory)
    }
}

struct FactSymbol: View {
    var name: String
    var style: AnyShapeStyle
    var isLarge: Bool

    var body: some View { Image(systemName: name).font(isLarge ? .title : .title3).foregroundStyle(style) }
}
