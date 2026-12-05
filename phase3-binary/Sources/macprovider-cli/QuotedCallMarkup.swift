import Foundation
import MacProviderCore

/// SPEC-018 §3.1: Qwen and GLM call openers that the model wrote as quoted
/// text are data, not calls.
///
/// Both reference templates write a call as its own markup after the
/// message text, never inside Markdown code or a quotation. An opener that
/// sits inside Markdown code, on a blockquote line or inside an open
/// quotation (`ProseState`) repeats call syntax from a prompt, document or
/// tool result. `marking` gives such an opener
/// `ControlTextShield.mark` before its last scalar, as the control-text
/// shield does for markup written with ordinary tokens, so no parser reads
/// it as structure; the mark is stripped where text leaves the runtime.
///
/// The marking is prefix-stable: whether an opener is quoted depends only on
/// the text before it, so a streamed prefix and the final text agree.
/// A genuine envelope (opener to its first close, or to the end) is copied
/// as is: its arguments may hold code fences or quotes of their own.
enum QuotedCallMarkup {
    struct Envelope {
        let open: [Unicode.Scalar]
        let close: [Unicode.Scalar]

        init(_ open: String, _ close: String) {
            self.open = Array(open.unicodeScalars)
            self.close = Array(close.unicodeScalars)
        }
    }

    static let qwenEnvelopes = [
        Envelope(ToolCallParser.toolCallOpen, "</tool_call>"),
        Envelope(ToolCallParser.functionOpen, ToolCallParser.functionClose),
    ]
    static let glmEnvelopes = [Envelope(ToolCallParser.toolCallOpen, "</tool_call>")]

    static func envelopes(_ grammar: ToolCallGrammar?) -> [Envelope] {
        switch grammar {
        case .qwen?: return qwenEnvelopes
        case .glm?: return glmEnvelopes
        default: return []
        }
    }

    /// Scalars after which an ASCII `"` or `'` opens a quotation.
    static let quoteLeaders: Set<Unicode.Scalar> = ["(", "[", "{", ":", "=", ","]
    /// Quotation marks tracked to their close on the same line: opening mark
    /// to the marks that close it. ASCII `"`, `«` and `‹` open only after
    /// whitespace, a line's start or a `quoteLeaders` scalar (so German
    /// `»…«` and breadcrumbs like `File » Save` open nothing). `'` and `‘`
    /// are not tracked (apostrophes); an opener right after an opening one
    /// is quoted.
    static let quotationCloses: [Unicode.Scalar: Set<Unicode.Scalar>] = [
        "\"": ["\""],
        "\u{201C}": ["\u{201D}"],
        "\u{201E}": ["\u{201C}", "\u{201D}"],
        "\u{300C}": ["\u{300D}"],
        "\u{300E}": ["\u{300F}"],
        "\u{00AB}": ["\u{00BB}"],
        "\u{2039}": ["\u{203A}"],
    ]
    static let ledQuotes: Set<Unicode.Scalar> = ["\"", "\u{00AB}", "\u{2039}"]
    /// Scalars that keep a line's lead open: list and blockquote markers, so
    /// a fence inside a list item or a blockquote is still a fence.
    static func isLeadMarker(_ scalar: Unicode.Scalar) -> Bool {
        "-*+>.)".unicodeScalars.contains(scalar) || ("0"..."9").contains(scalar)
    }

    /// Markdown context of the prose read so far (a CommonMark subset):
    /// fenced code (three or more backticks or tildes at a line's lead,
    /// after any indent, list or blockquote markers; a backtick fence whose
    /// line holds another backtick is inline code; a close is a line of the
    /// fence's run alone), indented code (four spaces after a blank line),
    /// backtick code spans within one line, `>` blockquote lines, and
    /// quotations within one line. Only `\n` and `\r` end a line. An open
    /// context that the rest of the text might not confirm (an unmatched
    /// backtick, an unclosed quotation) counts as quoting: whether an
    /// opener is quoted must not depend on text after it.
    struct ProseState: Equatable {
        var fenceScalar: Unicode.Scalar?
        var fenceLength = 0
        /// The open fence's closing run ended; it closes at the line's end
        /// unless more than spaces follow it.
        var fenceClosing = false
        /// A fence run opened on this line; it opens at the line's end.
        var pendingFenceScalar: Unicode.Scalar?
        var pendingFenceLength = 0
        /// The open (or pending) fence's indent: a close may be indented at
        /// most three more spaces.
        var fenceIndent = 0
        var pendingFenceIndent = 0
        var inlineTicks = 0
        var runScalar: Unicode.Scalar?
        var runLength = 0
        var runAtLead = false
        var runIndent = 0
        var lead = true
        var leadIndent = 0
        var lineHasText = false
        var previousLineBlank = true
        var indentedCode = false
        var blockquote = false
        var openQuote: Unicode.Scalar?
        var previous: Unicode.Scalar?
        var beforePrevious: Unicode.Scalar?

        mutating func consume(_ scalar: Unicode.Scalar) {
            defer {
                beforePrevious = previous
                previous = scalar
            }
            if let run = runScalar, scalar == run {
                runLength += 1
                return
            }
            finishRun()
            if scalar == "\n", previous == "\r" { return }
            switch scalar {
            case "\n", "\r":
                endLine()
            case " ", "\t":
                if lead { leadIndent += scalar == "\t" ? 4 : 1 }
            case "`", "~":
                noteText(scalar)
                fenceClosing = false
                if scalar == "`", pendingFenceScalar == "`" {
                    // A backtick fence's info string holds no backtick: the
                    // run was inline code.
                    inlineTicks = pendingFenceLength
                    pendingFenceScalar = nil
                    pendingFenceLength = 0
                }
                runScalar = scalar
                runLength = 1
                runAtLead = lead
                runIndent = leadIndent
                lead = false
            default:
                noteText(scalar)
                fenceClosing = false
                if lead {
                    if scalar == ">", fenceScalar == nil { blockquote = true }
                    if !QuotedCallMarkup.isLeadMarker(scalar) { lead = false }
                }
                noteQuotation(scalar)
            }
        }

        /// The line's first text decides indented code; a list item
        /// indented four spaces (a nested bullet) is not code.
        private mutating func noteText(_ scalar: Unicode.Scalar) {
            guard !lineHasText else { return }
            lineHasText = true
            if fenceScalar == nil, pendingFenceScalar == nil {
                let listItem = "-*+".unicodeScalars.contains(scalar) || ("0"..."9").contains(scalar)
                indentedCode = leadIndent >= 4 && (previousLineBlank || indentedCode) && !listItem
            }
        }

        private mutating func noteQuotation(_ scalar: Unicode.Scalar) {
            guard fenceScalar == nil, inlineTicks == 0 else { return }
            if let open = openQuote {
                if QuotedCallMarkup.quotationCloses[open]?.contains(scalar) == true { openQuote = nil }
                return
            }
            guard QuotedCallMarkup.quotationCloses[scalar] != nil else { return }
            if QuotedCallMarkup.ledQuotes.contains(scalar) {
                guard previous.map({ $0.properties.isWhitespace || QuotedCallMarkup.quoteLeaders.contains($0) }) ?? true || lead else { return }
            }
            openQuote = scalar
        }

        private mutating func endLine() {
            if let pending = pendingFenceScalar {
                fenceScalar = pending
                fenceLength = pendingFenceLength
                fenceIndent = pendingFenceIndent
                pendingFenceScalar = nil
                pendingFenceLength = 0
            } else if fenceClosing {
                fenceScalar = nil
                fenceLength = 0
            }
            fenceClosing = false
            previousLineBlank = !lineHasText
            lineHasText = false
            lead = true
            leadIndent = 0
            blockquote = false
            inlineTicks = 0
            openQuote = nil
        }

        private mutating func finishRun() {
            guard let run = runScalar else { return }
            let length = runLength
            runScalar = nil
            runLength = 0
            if runAtLead, length >= 3, pendingFenceScalar == nil {
                if let fence = fenceScalar {
                    if run == fence, length >= fenceLength, runIndent <= fenceIndent + 3 { fenceClosing = true }
                    return
                }
                if inlineTicks == 0 {
                    pendingFenceScalar = run
                    pendingFenceLength = length
                    pendingFenceIndent = runIndent
                    return
                }
            }
            guard fenceScalar == nil, pendingFenceScalar == nil, run == "`" else { return }
            if inlineTicks == 0 {
                inlineTicks = length
            } else if inlineTicks == length {
                inlineTicks = 0
            }
        }

        /// Whether an opener starting at the next scalar is quoted text.
        /// `callsFollowText` (GLM): the template writes the call right after
        /// the message text, on its last line, so a fence closed just before
        /// the opener is closed, and a blockquote line quotes only an opener
        /// that is the line's first text.
        func quotesNextOpener(callsFollowText: Bool) -> Bool {
            var settled = self
            settled.finishRun()
            let atLead = settled.lead
            settled.noteText("<")
            let inFence = settled.fenceScalar != nil && !(callsFollowText && settled.fenceClosing)
            let inBlockquote = settled.blockquote && (!callsFollowText || atLead)
            if inFence || settled.pendingFenceScalar != nil || settled.inlineTicks > 0
                || settled.indentedCode || inBlockquote || settled.openQuote != nil {
                return true
            }
            guard let previous else { return false }
            if previous == "\u{2018}" { return true }
            guard previous == "'" else { return false }
            guard let beforePrevious else { return true }
            return beforePrevious.properties.isWhitespace || QuotedCallMarkup.quoteLeaders.contains(beforePrevious)
        }

        /// The prose state after a genuine envelope that ends with `last`.
        func afterEnvelope(endingWith last: Unicode.Scalar) -> ProseState {
            var state = ProseState()
            state.lead = false
            state.lineHasText = true
            state.previousLineBlank = previousLineBlank
            state.previous = last
            return state
        }
    }

    /// Reads prose and envelopes in order; `run` may stop at any scalar and
    /// resume, so a streamed text is read once (`Incremental`).
    struct Scanner {
        let envelopes: [Envelope]
        var state: ProseState
        /// Inside a quoted envelope: its close. Every opener before it is
        /// marked too (Qwen's `<function=` in a quoted `<tool_call>`),
        /// whatever the prose context there.
        var quotedClose: [Unicode.Scalar]?
        /// The nesting level (index in `envelopes`) of the quoted envelope.
        var quotedLevel = 0
        /// Inside a genuine envelope: its close. Its body is copied as is.
        var genuineClose: [Unicode.Scalar]?
        var marked = false
        /// GLM: calls follow the message text on its last line.
        var callsFollowText = false

        init(envelopes: [Envelope], state: ProseState, callsFollowText: Bool) {
            self.envelopes = envelopes
            self.state = state
            self.callsFollowText = callsFollowText
        }

        /// Reads from `index` while it is below `limit`; a match at an
        /// index below `limit` may read past it. Returns where it stopped.
        mutating func run(
            _ scalars: [Unicode.Scalar], from start: Int, limit: Int, into output: inout String.UnicodeScalarView
        ) -> Int {
            var index = start
            while index < limit {
                let scalar = scalars[index]
                if let close = genuineClose {
                    if QuotedCallMarkup.matches(close, scalars, at: index) {
                        output.append(contentsOf: close)
                        state = state.afterEnvelope(endingWith: close[close.count - 1])
                        genuineClose = nil
                        index += close.count
                    } else {
                        output.append(scalar)
                        index += 1
                    }
                    continue
                }
                if let close = quotedClose, QuotedCallMarkup.matches(close, scalars, at: index) {
                    for part in close { state.consume(part) }
                    output.append(contentsOf: close)
                    quotedClose = nil
                    index += close.count
                    continue
                }
                if scalar == "<", let level = envelopes.firstIndex(where: { QuotedCallMarkup.matches($0.open, scalars, at: index) }) {
                    let envelope = envelopes[level]
                    // Inside a quoted envelope a nested opener (Qwen's
                    // `<function=` in `<tool_call>`) is part of the quote;
                    // an opener of the same or an outer level is judged on
                    // its own context and ends the quoted envelope.
                    let nested = quotedClose != nil && level > quotedLevel
                    if nested || state.quotesNextOpener(callsFollowText: callsFollowText) {
                        for (offset, part) in envelope.open.enumerated() {
                            if offset == envelope.open.count - 1 { output.append(ControlTextShield.mark) }
                            output.append(part)
                            state.consume(part)
                        }
                        if !nested {
                            quotedClose = envelope.close
                            quotedLevel = level
                        }
                        marked = true
                    } else {
                        output.append(contentsOf: envelope.open)
                        quotedClose = nil
                        genuineClose = envelope.close
                    }
                    index += envelope.open.count
                    continue
                }
                state.consume(scalar)
                output.append(scalar)
                index += 1
                // Prose after the quoting context closed (``"`<tool_call>` tags.``)
                // ends the quoted envelope: a later opener is judged on its own.
                if quotedClose != nil, !scalar.properties.isWhitespace,
                   !state.quotesNextOpener(callsFollowText: callsFollowText) {
                    quotedClose = nil
                }
            }
            return index
        }
    }

    /// `text` with every quoted opener of `grammar` marked. With `start`,
    /// the text's first scalar was already read into `start` (a reduced
    /// streaming view, `IncrementalToolText`) and is copied as is.
    static func marking(_ text: String, grammar: ToolCallGrammar?, start: ProseState? = nil) -> String {
        let envelopes = envelopes(grammar)
        guard !envelopes.isEmpty, text.unicodeScalars.contains("<") else { return text }
        let scalars = Array(text.unicodeScalars)
        var output = String.UnicodeScalarView()
        var scanner = Scanner(envelopes: envelopes, state: start ?? ProseState(), callsFollowText: grammar == .glm)
        var index = 0
        if start != nil, let first = scalars.first {
            output.append(first)
            index = 1
        }
        _ = scanner.run(scalars, from: index, limit: scalars.count, into: &output)
        return scanner.marked ? String(output) : text
    }

    /// `marking` over a growing text, reading only the scalars added since
    /// the previous call (#2317). The scan is committed up to a margin
    /// before the end; the scalars it read are checked against the next
    /// text, so a decoder that revises its tail restarts the scan.
    final class Incremental: @unchecked Sendable {
        private let envelopes: [Envelope]
        private let lookahead: Int
        private let callsFollowText: Bool
        private var previous = ""
        private var start: ProseState?
        private var scanner: Scanner
        private var committedUTF8 = 0
        private var verifiedUTF8 = 0
        private var output = String.UnicodeScalarView()

        init(grammar: ToolCallGrammar?) {
            envelopes = QuotedCallMarkup.envelopes(grammar)
            lookahead = envelopes.flatMap { [$0.open.count, $0.close.count] }.max() ?? 0
            callsFollowText = grammar == .glm
            scanner = Scanner(envelopes: envelopes, state: ProseState(), callsFollowText: callsFollowText)
        }

        func marking(_ text: String, start: ProseState? = nil) -> String {
            guard !envelopes.isEmpty else { return text }
            if start != self.start || !ModelRuntime.IncrementalStreamFilter.sharesPrefix(previous, text, utf8Count: verifiedUTF8) {
                self.start = start
                scanner = Scanner(envelopes: envelopes, state: start ?? ProseState(), callsFollowText: callsFollowText)
                committedUTF8 = 0
                verifiedUTF8 = 0
                output = String.UnicodeScalarView()
                if start != nil, let first = text.unicodeScalars.first {
                    output.append(first)
                    committedUTF8 = UTF8.width(first)
                    verifiedUTF8 = committedUTF8
                }
            }
            previous = text
            let utf8 = text.utf8
            let from = utf8.index(utf8.startIndex, offsetBy: min(committedUTF8, utf8.count))
            let rest = Array(text.unicodeScalars[from...])
            let limit = rest.count - 3 * lookahead
            if limit > 0 {
                let reached = scanner.run(rest, from: 0, limit: limit, into: &output)
                let verified = min(rest.count, reached + lookahead)
                committedUTF8 += rest[..<reached].reduce(0) { $0 + UTF8.width($1) }
                verifiedUTF8 = committedUTF8 + rest[reached..<verified].reduce(0) { $0 + UTF8.width($1) }
                return finish(text, rest: Array(rest[reached...]))
            }
            return finish(text, rest: rest)
        }

        /// The committed output plus the uncommitted tail read on a copy.
        private func finish(_ text: String, rest: [Unicode.Scalar]) -> String {
            var tail = scanner
            var tailOutput = String.UnicodeScalarView()
            _ = tail.run(rest, from: 0, limit: rest.count, into: &tailOutput)
            guard tail.marked else { return text }
            var whole = output
            whole.append(contentsOf: tailOutput)
            return String(whole)
        }
    }

    fileprivate static func matches(_ needle: [Unicode.Scalar], _ scalars: [Unicode.Scalar], at index: Int) -> Bool {
        guard index + needle.count <= scalars.count else { return false }
        for offset in needle.indices where scalars[index + offset] != needle[offset] {
            return false
        }
        return true
    }
}
