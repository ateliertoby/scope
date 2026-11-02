import AppKit
import SwiftUI

/// 命令面板的外觀。純呈現，不處理按鍵（見 `PaletteModel` 的說明）。
struct PaletteView: View {

    @Bindable var model: PaletteModel
    let onRun: (CommandItem) -> Void

    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)

                // 佔位文字要講清楚「網址也可以」：這一條是使用者唯一會看到的
                // 提示，而「打了網址會有一條前往」這件事只在打了之後才知道。
                TextField("輸入命令、分頁名或網址…", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17))
                    .focused($inputFocused)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)

            Divider()

            if model.visibleItems.isEmpty {
                Text("沒有符合的命令")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 28)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(model.visibleItems.enumerated()), id: \.element.id) { index, item in
                                row(item: item, isSelected: index == model.selection)
                                    .contentShape(Rectangle())
                                    .onTapGesture { onRun(item) }
                                    .id(item.id)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .onChange(of: model.selection) { _, newValue in
                        let list = model.visibleItems
                        guard list.indices.contains(newValue) else { return }
                        withAnimation(.easeOut(duration: 0.12)) {
                            proxy.scrollTo(list[newValue].id, anchor: .center)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .onAppear { inputFocused = true }
    }

    private func row(item: CommandItem, isSelected: Bool) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(.primary)
                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                .padding(.horizontal, 8)
        }
    }
}
