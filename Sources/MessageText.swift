import SwiftUI
import AppKit

// Keep the source message (including any reply marker) intact. Foundation
// already resolves Markdown escapes, nested emphasis, URL punctuation and tables.
struct ChatMarkdown {
    struct Block {
        var text = AttributedString()
        var heading = 0
        var quote = false
        var depth = 0
        var marker: String?
        var language: String?
        var divider = false
        var tableID: Int?
        var cells = [[AttributedString]]()
    }
    var blocks = [Block]()

    static func isWeb(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = url.host, !host.isEmpty else { return false }
        return url.user == nil && url.password == nil
    }

    private static func inline(_ source: AttributedSubstring) -> AttributedString {
        var result = AttributedString()
        for run in source.runs {
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.softBreak) || intent.contains(.lineBreak) {
                result.append(AttributedString("\n"))
                continue
            }
            var span = AttributedString(source[run.range])
            span.presentationIntent = nil
            span.imageURL = nil
            span.link = nil
            if intent.contains(.code) {
                span.font = .system(size: 13, design: .monospaced)
                span.backgroundColor = Color.primary.opacity(0.08)
            }
            if let link = run.link ?? run.imageURL, isWeb(link) {
                span.link = link
                span.underlineStyle = .single
            }
            result.append(span)
        }
        return result
    }

    init(_ source: String) {
        let parsed = (try? AttributedString(markdown: source, options:
            .init(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)))
            ?? AttributedString(source)
        var seen = Set<Int>()
        var lastRow: Int?
        for (intent, range) in parsed.runs[\.presentationIntent] {
            var block = Block()
            var ordered = false
            var row: Int?
            for part in (intent?.components ?? []).reversed() {
                switch part.kind {
                case .header(let level): block.heading = level
                case .blockQuote: block.quote = true
                case .orderedList: ordered = true
                case .unorderedList: ordered = false
                case .listItem(let number):
                    block.depth += 1
                    block.marker = seen.insert(part.identity).inserted ? (ordered ? "\(number)." : "•") : nil
                case .codeBlock(let language): block.language = language ?? ""
                case .thematicBreak: block.divider = true
                case .table: block.tableID = part.identity
                case .tableHeaderRow, .tableRow: row = part.identity
                default: break
                }
            }
            if let tableID = block.tableID, let row {
                if blocks.last?.tableID != tableID { blocks.append(block) }
                let i = blocks.count - 1
                if row != lastRow { blocks[i].cells.append([]); lastRow = row }
                let j = blocks[i].cells.count - 1
                blocks[i].cells[j].append(Self.inline(parsed[range]))
                continue
            }
            if block.language != nil {
                var code = String(parsed[range].characters)
                if code.last == "\n" { code.removeLast() }
                block.text = AttributedString(code)
            } else {
                block.text = Self.inline(parsed[range])
            }
            blocks.append(block)
        }
        if blocks.isEmpty && !source.isEmpty { blocks = [Block(text: AttributedString(source))] }
    }

    var preview: String {
        blocks.flatMap { block in block.cells.isEmpty ? [block.text] : block.cells.flatMap { $0 } }
            .map { String($0.characters) }.joined(separator: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

struct MessageText: View, Equatable {
    let source: String

    var body: some View {
        let blocks = ChatMarkdown(source).blocks
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks.indices, id: \.self) { index in
                let block = blocks[index]
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if block.depth > 0 {
                        Text(verbatim: block.marker ?? "").frame(minWidth: 12, alignment: .trailing)
                    }
                    content(block)
                }
                .padding(.leading, CGFloat(max(0, block.depth - 1)) * 16 + (block.quote ? 11 : 0))
                .overlay(alignment: .leading) {
                    if block.quote { Capsule().fill(.secondary.opacity(0.35)).frame(width: 3) }
                }
                .padding(.top, index == 0 ? 0 : block.depth > 0 ? 5 : 10)
            }
        }
        .tint(.primary)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            guard ChatMarkdown.isWeb(url) else { return .discarded }
            return .systemAction
        })
    }

    @ViewBuilder private func content(_ block: ChatMarkdown.Block) -> some View {
        if block.divider {
            Divider()
        } else if let language = block.language {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(verbatim: language.isEmpty ? "Code" : language).lineLimit(1)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(String(block.text.characters), forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.plain).help("Copy code").accessibilityLabel("Copy code")
                }.font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    Text(verbatim: String(block.text.characters)).font(.system(size: 12, design: .monospaced))
                        .fixedSize().lineSpacing(3)
                }
            }.padding(11).background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
        } else if !block.cells.isEmpty {
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 7) {
                    ForEach(block.cells.indices, id: \.self) { i in
                        let row = block.cells[i]
                        GridRow {
                            ForEach(row.indices, id: \.self) { j in
                                Text(row[j]).fontWeight(i == 0 ? .semibold : .regular)
                                    .frame(maxWidth: 190, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if i < block.cells.count - 1 { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }.font(.system(size: 13))
            }
        } else {
            Text(block.text)
                .font(block.heading > 0 ? .system(size: block.heading == 1 ? 18 : 16, weight: .semibold) : .system(size: 14))
                .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
    }
}
