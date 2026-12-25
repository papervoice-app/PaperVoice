import Foundation

/// Rule-based converter from LaTeX math expressions to natural spoken English.
public enum LatexSpeech {

    public static func verbalize(_ latex: String) -> String {
        let trimmed = stripMathDelimiters(latex)
        guard !trimmed.isEmpty else { return "" }

        let tokens = tokenize(trimmed)
        var parser = Parser(tokens: tokens)
        let exprs = parser.parseSequence(stopAt: nil)
        let spoken = renderSequence(exprs)
        return sanitizeOutput(spoken)
    }

    // MARK: - Math Delimiter Stripping

    private static func stripMathDelimiters(_ input: String) -> String {
        var s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("$$") && s.hasSuffix("$$") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2))
        } else if s.hasPrefix("$") && s.hasSuffix("$") && s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        } else if s.hasPrefix(#"\["#) && s.hasSuffix(#"\]"#) && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2))
        } else if s.hasPrefix(#"\("#) && s.hasSuffix(#"\)"#) && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2))
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Lexer

    private enum Token: Equatable {
        case command(String)
        case word(String)
        case number(String)
        case openBrace
        case closeBrace
        case openParen
        case closeParen
        case openBracket
        case closeBracket
        case underscore
        case caret
        case pipe
        case doublePipe
        case newline
        case symbol(String)
    }

    private static func tokenize(_ input: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(input)
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace {
                i += 1
                continue
            }

            if c == "\\" {
                i += 1
                guard i < chars.count else { break }
                let next = chars[i]
                if next == "\\" {
                    tokens.append(.newline)
                    i += 1
                } else if next == "|" {
                    tokens.append(.doublePipe)
                    i += 1
                } else if next == "{" {
                    tokens.append(.command("{"))
                    i += 1
                } else if next == "}" {
                    tokens.append(.command("}"))
                    i += 1
                } else if next.isLetter {
                    var name = ""
                    while i < chars.count && chars[i].isLetter {
                        name.append(chars[i])
                        i += 1
                    }
                    if i < chars.count && chars[i] == "*" {
                        name.append("*")
                        i += 1
                    }
                    tokens.append(.command(name))
                } else {
                    tokens.append(.command(String(next)))
                    i += 1
                }
                continue
            }

            switch c {
            case "{":
                tokens.append(.openBrace); i += 1
            case "}":
                tokens.append(.closeBrace); i += 1
            case "(":
                tokens.append(.openParen); i += 1
            case ")":
                tokens.append(.closeParen); i += 1
            case "[":
                tokens.append(.openBracket); i += 1
            case "]":
                tokens.append(.closeBracket); i += 1
            case "_":
                tokens.append(.underscore); i += 1
            case "^":
                tokens.append(.caret); i += 1
            case "|":
                tokens.append(.pipe); i += 1
            case "&":
                i += 1 // alignment tab ignored unless handled by cases
            case "%":
                // Skip LaTeX comment to end of line
                while i < chars.count && chars[i] != "\n" { i += 1 }
            default:
                if c.isNumber {
                    var num = ""
                    while i < chars.count && (chars[i].isNumber || (chars[i] == "." && i + 1 < chars.count && chars[i + 1].isNumber)) {
                        num.append(chars[i])
                        i += 1
                    }
                    tokens.append(.number(num))
                } else if c.isLetter {
                    var word = ""
                    while i < chars.count && chars[i].isLetter {
                        word.append(chars[i])
                        i += 1
                    }
                    tokens.append(.word(word))
                } else {
                    tokens.append(.symbol(String(c)))
                    i += 1
                }
            }
        }
        return tokens
    }

    // MARK: - AST

    private enum DelimKind: Equatable {
        case paren
        case bracket
        case brace
        case abs
        case norm
        case angle
        case floor
        case ceil
    }

    private indirect enum Expr: Equatable {
        case group([Expr])
        case frac(num: Expr, den: Expr)
        case sqrt(index: Expr?, body: Expr)
        case binom(n: Expr, k: Expr)
        case accent(kind: String, body: Expr)
        case bigOp(name: String, sub: Expr?, sup: Expr?)
        case expectation(sub: Expr?, sup: Expr?)
        case scripted(base: Expr, sub: Expr?, sup: Expr?)
        case delimited(kind: DelimKind, body: [Expr], sub: Expr?, sup: Expr?)
        case matrix
        case cases([[Expr]])
        case textContent(String)
        case atom(String, callable: Bool)
        case op(String)
        case punct(String)
        case separator
    }

    // MARK: - Tables

    private static let greekLetters: [String: String] = [
        "alpha": "alpha", "beta": "beta", "gamma": "gamma", "delta": "delta",
        "epsilon": "epsilon", "varepsilon": "epsilon", "zeta": "zeta", "eta": "eta",
        "theta": "theta", "vartheta": "theta", "iota": "iota", "kappa": "kappa",
        "lambda": "lambda", "mu": "mu", "nu": "nu", "xi": "xi",
        "pi": "pi", "varpi": "pi", "rho": "rho", "varrho": "rho",
        "sigma": "sigma", "varsigma": "sigma", "tau": "tau", "upsilon": "upsilon",
        "phi": "phi", "varphi": "phi", "chi": "chi", "psi": "psi", "omega": "omega",
        "Gamma": "Gamma", "Delta": "Delta", "Theta": "Theta", "Lambda": "Lambda",
        "Xi": "Xi", "Pi": "Pi", "Sigma": "Sigma", "Upsilon": "Upsilon",
        "Phi": "Phi", "Psi": "Psi", "Omega": "Omega",
    ]

    private static let functionWords: [String: String] = [
        "log": "log", "ln": "natural log", "lg": "log", "exp": "exp",
        "sin": "sine", "cos": "cosine", "tan": "tangent",
        "cot": "cotangent", "sec": "secant", "csc": "cosecant",
        "arcsin": "arc sine", "arccos": "arc cosine", "arctan": "arc tangent",
        "sinh": "hyperbolic sine", "cosh": "hyperbolic cosine", "tanh": "hyperbolic tangent",
        "det": "determinant", "dim": "dimension", "ker": "kernel",
        "rank": "rank", "tr": "trace", "var": "variance", "cov": "covariance",
        "Pr": "probability", "gcd": "gcd", "deg": "degree",
        "softmax": "softmax", "sigmoid": "sigmoid", "relu": "relu",
    ]

    private static let bigOpNames: [String: String] = [
        "sum": "the sum", "prod": "the product",
        "int": "the integral", "iint": "the double integral",
        "iiint": "the triple integral", "oint": "the contour integral",
        "lim": "the limit", "limsup": "the limit superior", "liminf": "the limit inferior",
        "sup": "the supremum", "inf": "the infimum",
        "max": "the max", "min": "the min",
        "argmax": "the argmax", "argmin": "the argmin",
        "bigcup": "the union", "bigcap": "the intersection",
        "bigoplus": "the direct sum", "bigotimes": "the tensor product",
    ]

    private static let accentWords: [String: String] = [
        "hat": "hat", "widehat": "hat",
        "bar": "bar", "overline": "bar",
        "tilde": "tilde", "widetilde": "tilde",
        "dot": "dot", "ddot": "double dot",
        "vec": "vector",
    ]

    private static let commandOperators: [String: String] = [
        "cdot": "times", "times": "times", "ast": "times", "star": "star",
        "div": "divided by", "pm": "plus or minus", "mp": "minus or plus",
        "leq": "less than or equal to", "le": "less than or equal to",
        "geq": "greater than or equal to", "ge": "greater than or equal to",
        "neq": "not equal to", "ne": "not equal to",
        "approx": "approximately", "simeq": "approximately equal to",
        "cong": "congruent to", "equiv": "is equivalent to",
        "sim": "distributed as", "propto": "is proportional to",
        "ll": "much less than", "gg": "much greater than",
        "mid": "given", "nmid": "does not divide",
        "succ": "is preferred over", "prec": "is less preferred than",
        "succeq": "is preferred over or equal to", "preceq": "precedes or equals",
        "to": "to", "rightarrow": "to", "longrightarrow": "to",
        "leftarrow": "from", "longleftarrow": "from",
        "mapsto": "maps to",
        "Rightarrow": "implies", "implies": "implies",
        "Leftarrow": "is implied by",
        "Leftrightarrow": "if and only if", "iff": "if and only if",
        "in": "in", "notin": "not in", "ni": "contains",
        "subset": "subset of", "subseteq": "subset of or equal to",
        "supset": "superset of", "supseteq": "superset of or equal to",
        "cup": "union", "cap": "intersection",
        "setminus": "set minus",
        "land": "and", "wedge": "and", "lor": "or", "vee": "or",
        "circ": "composed with", "oplus": "plus", "otimes": "tensor product",
        "mod": "mod", "bmod": "mod", "pmod": "mod",
    ]

    private static let standaloneSymbols: [String: String] = [
        "forall": "for all", "exists": "there exists", "nexists": "there does not exist",
        "neg": "not", "lnot": "not",
        "infty": "infinity", "partial": "partial", "nabla": "gradient",
        "emptyset": "empty set", "varnothing": "empty set",
        "dots": "dot dot dot", "ldots": "dot dot dot", "cdots": "dot dot dot",
        "vdots": "dot dot dot", "ddots": "dot dot dot",
        "dagger": "dagger", "ddagger": "double dagger",
        "top": "transpose", "bot": "bottom", "prime": "prime",
        "ell": "l", "hbar": "h bar", "imath": "i", "jmath": "j",
        "Re": "real part", "Im": "imaginary part",
        "aleph": "aleph", "angle": "angle", "triangle": "triangle",
        "checkmark": "check",
    ]

    private static let textWrapperCommands: Set<String> = [
        "text", "textrm", "textsf", "texttt", "textbf", "textit", "textup", "textsc",
        "emph", "mbox", "hbox", "mathrm", "mathit", "mathbf", "mathcal", "mathsf",
        "mathtt", "mathfrak", "mathscr", "boldsymbol", "bm", "pmb", "underline",
        "boxed", "operatorname", "operatorname*"
    ]

    private static let dropArgCommands: Set<String> = [
        "label", "tag", "ref", "eqref", "cite", "hspace", "hspace*",
        "vspace", "vspace*", "phantom", "hphantom", "vphantom",
        "color", "rule", "kern", "mkern", "mskip"
    ]

    private static let spacingOrIgnoreCommands: Set<String> = [
        ",", ";", ":", "!", " ", "quad", "qquad", "enspace", "thinspace",
        "displaystyle", "textstyle", "scriptstyle", "scriptscriptstyle",
        "limits", "nolimits", "big", "Big", "bigg", "Bigg",
        "bigl", "bigr", "Bigl", "Bigr", "biggl", "biggr", "Biggl", "Biggr",
        "bigm", "Bigm", "phantom", "nonumber", "notag"
    ]

    private static let matrixEnvs: Set<String> = [
        "matrix", "pmatrix", "bmatrix", "Bmatrix", "vmatrix", "Vmatrix", "smallmatrix", "array"
    ]

    private static let alignEnvs: Set<String> = [
        "aligned", "align", "align*", "gather", "gather*", "split", "multline", "multline*",
        "eqnarray", "eqnarray*", "equation", "equation*", "flalign", "flalign*"
    ]

    // MARK: - Parser

    private struct Parser {
        let tokens: [Token]
        var pos: Int = 0

        var isAtEnd: Bool { pos >= tokens.count }
        func peek(_ offset: Int = 0) -> Token? {
            let idx = pos + offset
            return idx < tokens.count ? tokens[idx] : nil
        }

        mutating func advance() -> Token? {
            guard pos < tokens.count else { return nil }
            let t = tokens[pos]
            pos += 1
            return t
        }

        enum StopCondition {
            case closeBrace
            case closeParen
            case closeBracket
            case rightDelim
            case rVert
            case rvert
            case rangle
            case rfloor
            case rceil
            case doublePipe
            case endEnv(String)
        }

        private func matchesStop(_ stop: StopCondition?) -> Bool {
            guard let stop, let tok = peek() else { return false }
            switch (stop, tok) {
            case (.closeBrace, .closeBrace): return true
            case (.closeParen, .closeParen): return true
            case (.closeBracket, .closeBracket): return true
            case (.doublePipe, .doublePipe): return true
            case (.rightDelim, .command("right")): return true
            case (.rVert, .command("rVert")): return true
            case (.rvert, .command("rvert")): return true
            case (.rangle, .command("rangle")): return true
            case (.rfloor, .command("rfloor")): return true
            case (.rceil, .command("rceil")): return true
            case (.endEnv(let name), .command("end")):
                if case .openBrace? = peek(1), case .word(let endName)? = peek(2), endName == name {
                    return true
                }
                // Also handle align* where * may be separate symbol
                if case .openBrace? = peek(1), case .word(let endName)? = peek(2),
                   case .symbol("*")? = peek(3), "\(endName)*" == name {
                    return true
                }
                return false
            default:
                return false
            }
        }

        mutating func parseSequence(stopAt stop: StopCondition?) -> [Expr] {
            var items: [Expr] = []
            while !isAtEnd && !matchesStop(stop) {
                if let expr = parseItem(stopAt: stop) {
                    items.append(expr)
                }
            }
            return items
        }

        private mutating func parseItem(stopAt stop: StopCondition?) -> Expr? {
            guard let atom = parseBaseAtom(stopAt: stop) else { return nil }

            // Attach subscript / superscript in any order
            var sub: Expr?
            var sup: Expr?
            while let tok = peek() {
                if tok == .underscore && sub == nil {
                    _ = advance()
                    sub = parseArg()
                } else if tok == .caret && sup == nil {
                    _ = advance()
                    sup = parseArg()
                } else if tok == .symbol("'") && sup == nil {
                    _ = advance()
                    sup = .atom("prime", callable: false)
                } else {
                    break
                }
            }

            switch atom {
            case .bigOp(let name, let existingSub, let existingSup):
                return .bigOp(name: name, sub: sub ?? existingSub, sup: sup ?? existingSup)
            case .expectation(let existingSub, let existingSup):
                return .expectation(sub: sub ?? existingSub, sup: sup ?? existingSup)
            case .delimited(let kind, let body, let existingSub, let existingSup):
                return .delimited(kind: kind, body: body, sub: sub ?? existingSub, sup: sup ?? existingSup)
            default:
                if sub != nil || sup != nil {
                    return .scripted(base: atom, sub: sub, sup: sup)
                }
                return atom
            }
        }

        private mutating func parseArg() -> Expr {
            guard let tok = peek() else { return .group([]) }
            if tok == .openBrace {
                _ = advance()
                let inner = parseSequence(stopAt: .closeBrace)
                if peek() == .closeBrace { _ = advance() }
                return inner.count == 1 ? inner[0] : .group(inner)
            }
            return parseBaseAtom(stopAt: nil) ?? .group([])
        }

        private mutating func parseTextArgRaw() -> String {
            guard let tok = peek() else { return "" }
            if tok != .openBrace {
                if let e = parseBaseAtom(stopAt: nil) {
                    return renderExpr(e)
                }
                return ""
            }
            _ = advance() // consume {
            var depth = 1
            var parts: [String] = []
            while !isAtEnd && depth > 0 {
                guard let t = advance() else { break }
                switch t {
                case .openBrace:
                    depth += 1
                case .closeBrace:
                    depth -= 1
                case .word(let w):
                    parts.append(w)
                case .number(let n):
                    parts.append(n)
                case .symbol(let s):
                    parts.append(s)
                case .openParen:
                    parts.append("(")
                case .closeParen:
                    parts.append(")")
                case .openBracket:
                    parts.append("[")
                case .closeBracket:
                    parts.append("]")
                case .underscore:
                    parts.append(" ")
                case .caret:
                    parts.append(" ")
                case .pipe:
                    parts.append(" ")
                case .doublePipe:
                    parts.append(" ")
                case .newline:
                    parts.append(" ")
                case .command(let cmd):
                    if let g = greekLetters[cmd] {
                        parts.append(g)
                    } else if let s = standaloneSymbols[cmd] {
                        parts.append(s)
                    } else if ["%", "#", "$", "&"].contains(cmd) {
                        // Escaped printed character; TextNormalizer speaks it.
                        parts.append(cmd)
                    } else if cmd == " " || cmd == "," || cmd == ";" {
                        parts.append(" ")
                    }
                }
            }
            return parts.joined(separator: " ")
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private mutating func parseEnvName() -> String {
            guard peek() == .openBrace else { return "" }
            _ = advance()
            var name = ""
            while !isAtEnd && peek() != .closeBrace {
                switch advance() {
                case .word(let w): name += w
                case .symbol(let s): name += s
                case .number(let n): name += n
                default: break
                }
            }
            if peek() == .closeBrace { _ = advance() }
            return name
        }

        private mutating func skipEnvironment(name: String) {
            var depth = 1
            while !isAtEnd && depth > 0 {
                guard let t = advance() else { break }
                if t == .command("begin") {
                    let sub = parseEnvName()
                    if sub == name { depth += 1 }
                } else if t == .command("end") {
                    let sub = parseEnvName()
                    if sub == name { depth -= 1 }
                }
            }
        }

        private mutating func parseBaseAtom(stopAt stop: StopCondition?) -> Expr? {
            guard let tok = peek() else { return nil }
            if matchesStop(stop) { return nil }

            switch tok {
            case .openBrace:
                _ = advance()
                let inner = parseSequence(stopAt: .closeBrace)
                if peek() == .closeBrace { _ = advance() }
                return inner.count == 1 ? inner[0] : .group(inner)

            case .closeBrace:
                _ = advance()
                return nil

            case .openParen:
                _ = advance()
                let inner = parseSequence(stopAt: .closeParen)
                if peek() == .closeParen { _ = advance() }
                return .delimited(kind: .paren, body: inner, sub: nil, sup: nil)

            case .closeParen:
                _ = advance()
                return nil

            case .openBracket:
                _ = advance()
                let inner = parseSequence(stopAt: .closeBracket)
                if peek() == .closeBracket { _ = advance() }
                return .delimited(kind: .bracket, body: inner, sub: nil, sup: nil)

            case .closeBracket:
                _ = advance()
                return nil

            case .doublePipe:
                _ = advance()
                let inner = parseSequence(stopAt: .doublePipe)
                if peek() == .doublePipe { _ = advance() }
                return .delimited(kind: .norm, body: inner, sub: nil, sup: nil)

            case .pipe:
                _ = advance()
                // Treat lone pipe as separator/given unless paired later in renderSequence
                return .op("|")

            case .newline:
                _ = advance()
                return .separator

            case .underscore, .caret:
                // Orphan sub/superscript without preceding base
                _ = advance()
                let arg = parseArg()
                return arg

            case .word(let w):
                _ = advance()
                return .atom(w, callable: true)

            case .number(let n):
                _ = advance()
                return .atom(n, callable: false)

            case .symbol(let s):
                _ = advance()
                switch s {
                case "=": return .op("equals")
                case "+": return .op("plus")
                case "-": return .op("minus")
                case "*": return .op("times")
                case "/": return .op("over")
                case "<": return .op("less than")
                case ">": return .op("greater than")
                case ",": return .punct(",")
                case ";": return .punct(",")
                case ":": return .punct(":")
                case "~": return .op("distributed as")
                case "'": return .atom("prime", callable: false)
                case "!": return .atom("factorial", callable: false)
                case ".": return .atom(".", callable: false)
                default: return .atom(s, callable: false)
                }

            case .command(let cmd):
                _ = advance()
                return parseCommand(cmd)
            }
        }

        private mutating func parseCommand(_ cmd: String) -> Expr? {
            if spacingOrIgnoreCommands.contains(cmd) {
                return nil
            }

            if cmd == "frac" || cmd == "dfrac" || cmd == "tfrac" || cmd == "cfrac" {
                let num = parseArg()
                let den = parseArg()
                return .frac(num: num, den: den)
            }

            if cmd == "binom" || cmd == "dbinom" || cmd == "tbinom" {
                let n = parseArg()
                let k = parseArg()
                return .binom(n: n, k: k)
            }

            if cmd == "sqrt" {
                var index: Expr?
                if peek() == .openBracket {
                    _ = advance()
                    let idxSeq = parseSequence(stopAt: .closeBracket)
                    if peek() == .closeBracket { _ = advance() }
                    index = idxSeq.count == 1 ? idxSeq[0] : .group(idxSeq)
                }
                let body = parseArg()
                return .sqrt(index: index, body: body)
            }

            if let accentWord = accentWords[cmd] {
                let body = parseArg()
                return .accent(kind: accentWord, body: body)
            }

            if let opName = bigOpNames[cmd] {
                return .bigOp(name: opName, sub: nil, sup: nil)
            }

            if cmd == "mathbb" {
                let raw = parseTextArgRaw()
                switch raw {
                case "E": return .expectation(sub: nil, sup: nil)
                case "P": return .atom("probability", callable: true)
                case "R": return .atom("the real numbers", callable: false)
                case "N": return .atom("the natural numbers", callable: false)
                case "Z": return .atom("the integers", callable: false)
                case "C": return .atom("the complex numbers", callable: false)
                case "Q": return .atom("the rational numbers", callable: false)
                default: return .atom(raw, callable: false)
                }
            }

            if cmd == "mathcal" || cmd == "mathfrak" || cmd == "mathscr" || cmd == "mathbf"
                || cmd == "mathrm" || cmd == "mathit" || cmd == "mathsf" || cmd == "mathtt"
                || cmd == "boldsymbol" || cmd == "bm" || cmd == "pmb" {
                let inner = parseArg()
                if case .atom(let s, _) = inner {
                    return .atom(s, callable: true)
                }
                return inner
            }

            if textWrapperCommands.contains(cmd) {
                let raw = parseTextArgRaw()
                if raw.isEmpty { return nil }
                return .textContent(raw)
            }

            if cmd == "textcolor" {
                _ = parseArg() // color name
                return parseArg()
            }

            if dropArgCommands.contains(cmd) {
                if peek() == .openBrace {
                    _ = parseTextArgRaw()
                }
                return nil
            }

            if cmd == "left" {
                return parseLeftRightDelimited()
            }
            if cmd == "right" {
                // Unmatched \right: consume delimiter token
                _ = advance()
                return nil
            }

            if cmd == "lVert" {
                let inner = parseSequence(stopAt: .rVert)
                if peek() == .command("rVert") { _ = advance() }
                return .delimited(kind: .norm, body: inner, sub: nil, sup: nil)
            }
            if cmd == "lvert" {
                let inner = parseSequence(stopAt: .rvert)
                if peek() == .command("rvert") { _ = advance() }
                return .delimited(kind: .abs, body: inner, sub: nil, sup: nil)
            }
            if cmd == "langle" {
                let inner = parseSequence(stopAt: .rangle)
                if peek() == .command("rangle") { _ = advance() }
                return .delimited(kind: .angle, body: inner, sub: nil, sup: nil)
            }
            if cmd == "lfloor" {
                let inner = parseSequence(stopAt: .rfloor)
                if peek() == .command("rfloor") { _ = advance() }
                return .delimited(kind: .floor, body: inner, sub: nil, sup: nil)
            }
            if cmd == "lceil" {
                let inner = parseSequence(stopAt: .rceil)
                if peek() == .command("rceil") { _ = advance() }
                return .delimited(kind: .ceil, body: inner, sub: nil, sup: nil)
            }

            if cmd == "begin" {
                let env = parseEnvName()
                if matrixEnvs.contains(env) {
                    skipEnvironment(name: env)
                    return .matrix
                }
                if env == "cases" {
                    let body = parseSequence(stopAt: .endEnv(env))
                    if peek() == .command("end") { _ = advance(); _ = parseEnvName() }
                    var rows: [[Expr]] = [[]]
                    for expr in body {
                        if expr == .separator {
                            rows.append([])
                        } else {
                            rows[rows.count - 1].append(expr)
                        }
                    }
                    return .cases(rows.filter { !$0.isEmpty })
                }
                if alignEnvs.contains(env) {
                    let body = parseSequence(stopAt: .endEnv(env))
                    if peek() == .command("end") { _ = advance(); _ = parseEnvName() }
                    return .group(body)
                }
                // Unknown environment: parse contents
                let body = parseSequence(stopAt: .endEnv(env))
                if peek() == .command("end") { _ = advance(); _ = parseEnvName() }
                return .group(body)
            }
            if cmd == "end" {
                _ = parseEnvName()
                return nil
            }

            if let greek = greekLetters[cmd] {
                return .atom(greek, callable: true)
            }
            if let fn = functionWords[cmd] {
                return .atom(fn, callable: true)
            }
            if let opWord = commandOperators[cmd] {
                return .op(opWord)
            }
            if let symWord = standaloneSymbols[cmd] {
                return .atom(symWord, callable: false)
            }
            if cmd == "{" {
                let inner = parseSequence(stopAt: .closeBrace)
                return .delimited(kind: .brace, body: inner, sub: nil, sup: nil)
            }
            if cmd == "}" {
                return nil
            }

            // Escaped characters that are printed, and so must be spoken: 33.3\%, \#TP, \$5
            switch cmd {
            case "%":
                return .atom("percent", callable: false)
            case "#":
                if case .number? = peek() { return .atom("number", callable: false) }
                return .atom("number of", callable: false)
            case "$":
                if case .number(let amount)? = peek() {
                    _ = advance()
                    return .atom("$\(amount)", callable: false)
                }
                return .atom("dollars", callable: false)
            case "&":
                return .op("and")
            default:
                break
            }

            // Unknown command: dropped per specification
            return nil
        }

        private mutating func parseLeftRightDelimited() -> Expr? {
            guard let delimTok = advance() else { return nil }
            let kind: DelimKind
            switch delimTok {
            case .openParen: kind = .paren
            case .openBracket: kind = .bracket
            case .command("{"): kind = .brace
            case .pipe, .command("lvert"): kind = .abs
            case .doublePipe, .command("lVert"): kind = .norm
            case .command("langle"): kind = .angle
            case .command("lfloor"): kind = .floor
            case .command("lceil"): kind = .ceil
            case .symbol("."):
                let inner = parseSequence(stopAt: .rightDelim)
                consumeRightDelim()
                return .group(inner)
            default:
                let inner = parseSequence(stopAt: .rightDelim)
                consumeRightDelim()
                return .delimited(kind: .paren, body: inner, sub: nil, sup: nil)
            }

            let inner = parseSequence(stopAt: .rightDelim)
            consumeRightDelim()
            return .delimited(kind: kind, body: inner, sub: nil, sup: nil)
        }

        private mutating func consumeRightDelim() {
            if peek() == .command("right") {
                _ = advance()
                _ = advance() // closing delimiter token (e.g., ), ], |, ., \rVert)
            }
        }
    }

    // MARK: - Verbalizer / Renderer

    private static func renderSequence(_ exprs: [Expr]) -> String {
        let resolved = resolveInlinePipes(exprs)
        var parts: [String] = []
        var i = 0

        while i < resolved.count {
            let expr = resolved[i]

            // Handle function/symbol application followed by parentheses: f(x), \sigma(...), P(...), \text{odds}_\theta(...)
            if isCallable(expr),
               i + 1 < resolved.count,
               case .delimited(let kind, let body, let sub, let sup) = resolved[i + 1],
               (kind == .paren || (kind == .bracket && isExpectationOrProb(expr))) {
                let headText = renderExpr(expr)
                let bodyText = renderSequence(body)
                var combined = "\(headText) of \(bodyText)"
                if let sub {
                    combined += " sub \(renderExpr(sub))"
                }
                if let sup {
                    combined += " \(renderSuperscript(sup))"
                }
                parts.append(combined)
                i += 2
                continue
            }

            // Handle bigOp (\sum, \prod, \int, \lim...) followed by its operand/body
            if case .bigOp(let name, let sub, let sup) = expr {
                parts.append(renderBigOp(name: name, sub: sub, sup: sup))
                i += 1
                continue
            }

            // Handle expectation \mathbb{E}_{...}[...]
            if case .expectation(let sub, let sup) = expr {
                var text = "expected value"
                if let sub {
                    text += " over \(renderExpr(sub))"
                }
                if let sup {
                    text += " \(renderSuperscript(sup))"
                }
                if i + 1 < resolved.count,
                   case .delimited(let kind, let body, let dSub, let dSup) = resolved[i + 1],
                   kind == .bracket || kind == .paren {
                    text += " of \(renderSequence(body))"
                    if let dSub { text += " sub \(renderExpr(dSub))" }
                    if let dSup { text += " \(renderSuperscript(dSup))" }
                    parts.append(text)
                    i += 2
                    continue
                }
                parts.append(text)
                i += 1
                continue
            }

            // Handle unary minus before number/atom/fraction: e.g. "= -\frac{1}{n}"
            if expr == .op("minus"), i + 1 < resolved.count {
                let prevIsUnaryContext = (i == 0) || isOperatorOrPunct(resolved[i - 1])
                if prevIsUnaryContext {
                    parts.append("minus")
                    i += 1
                    continue
                }
            }

            let rendered = renderExpr(expr)
            if !rendered.isEmpty {
                if expr == .punct(","), let last = parts.popLast() {
                    parts.append(last + ",")
                } else if expr == .punct(":"), let last = parts.popLast() {
                    parts.append(last + ":")
                } else {
                    parts.append(rendered)
                }
            }
            i += 1
        }

        return parts.joined(separator: " ")
    }

    private static func resolveInlinePipes(_ exprs: [Expr]) -> [Expr] {
        let pipeIndices = exprs.indices.filter { exprs[$0] == .op("|") }
        guard !pipeIndices.isEmpty else { return exprs }

        // Even number of bare `|` pipes: pair them as absolute value delimiters
        if pipeIndices.count % 2 == 0 {
            var out: [Expr] = []
            var idx = 0
            while idx < exprs.count {
                if exprs[idx] == .op("|"),
                   let closeIdx = pipeIndices.first(where: { $0 > idx }) {
                    let inner = Array(exprs[(idx + 1)..<closeIdx])
                    out.append(.delimited(kind: .abs, body: inner, sub: nil, sup: nil))
                    idx = closeIdx + 1
                    continue
                }
                out.append(exprs[idx])
                idx += 1
            }
            return out
        }

        // Odd number (typically 1 inside P(A | B)): interpret as "given"
        return exprs.map { $0 == .op("|") ? .op("given") : $0 }
    }

    private static func isCallable(_ expr: Expr) -> Bool {
        switch expr {
        case .atom(_, let callable):
            return callable
        case .textContent:
            return true
        case .scripted(let base, _, _):
            return isCallable(base)
        case .accent(_, let body):
            return isCallable(body)
        default:
            return false
        }
    }

    private static func isExpectationOrProb(_ expr: Expr) -> Bool {
        switch expr {
        case .atom(let s, _):
            return s == "probability" || s == "Pr" || s == "P"
        case .expectation:
            return true
        default:
            return false
        }
    }

    private static func isOperatorOrPunct(_ expr: Expr) -> Bool {
        switch expr {
        case .op, .punct, .separator: return true
        default: return false
        }
    }

    private static func renderExpr(_ expr: Expr) -> String {
        switch expr {
        case .group(let items):
            return renderSequence(items)

        case .frac(let num, let den):
            let numText = renderExpr(num)
            let denText = renderExpr(den)
            if isSimpleAtom(num) && isSimpleAtom(den) {
                return "\(numText) over \(denText)"
            }
            return "the fraction \(numText) over \(denText)"

        case .sqrt(let index, let body):
            let bodyText = renderExpr(body)
            if let index {
                let idxText = renderExpr(index)
                if idxText == "3" {
                    return "the cube root of \(bodyText)"
                }
                return "the \(idxText)th root of \(bodyText)"
            }
            return "the square root of \(bodyText)"

        case .binom(let n, let k):
            return "\(renderExpr(n)) choose \(renderExpr(k))"

        case .accent(let kind, let body):
            let bodyText = renderExpr(body)
            if kind == "vector" {
                return "vector \(bodyText)"
            }
            return "\(bodyText) \(kind)"

        case .bigOp(let name, let sub, let sup):
            return renderBigOp(name: name, sub: sub, sup: sup)

        case .expectation(let sub, let sup):
            var text = "expected value"
            if let sub { text += " over \(renderExpr(sub))" }
            if let sup { text += " \(renderSuperscript(sup))" }
            return text

        case .scripted(let base, let sub, let sup):
            var out = renderExpr(base)
            if let sub {
                let subText = renderExpr(sub)
                if !subText.isEmpty {
                    out += " sub \(subText)"
                }
            }
            if let sup {
                let supText = renderSuperscript(sup)
                if !supText.isEmpty {
                    out += " \(supText)"
                }
            }
            return out

        case .delimited(let kind, let body, let sub, let sup):
            let inner = renderSequence(body)
            var out: String
            switch kind {
            case .norm:
                out = "the norm of \(inner)"
            case .abs:
                out = "the absolute value of \(inner)"
            case .angle:
                out = "the inner product of \(inner)"
            case .floor:
                out = "the floor of \(inner)"
            case .ceil:
                out = "the ceiling of \(inner)"
            case .paren, .bracket, .brace:
                out = inner
            }
            if let sub {
                let subText = renderExpr(sub)
                if !subText.isEmpty { out += " sub \(subText)" }
            }
            if let sup {
                let supText = renderSuperscript(sup)
                if !supText.isEmpty { out += " \(supText)" }
            }
            return out

        case .matrix:
            return "a matrix"

        case .cases(let rows):
            let renderedRows = rows.map { renderSequence($0) }.filter { !$0.isEmpty }
            return renderedRows.joined(separator: ", or ")

        case .textContent(let s):
            return s

        case .atom(let s, _):
            return s

        case .op(let s):
            return s

        case .punct(let s):
            return s

        case .separator:
            return ","
        }
    }

    private static func renderBigOp(name: String, sub: Expr?, sup: Expr?) -> String {
        var parts = [name]
        if let sub, let sup {
            let subText = renderExpr(sub)
            let supText = renderExpr(sup)
            if name == "the limit" {
                parts.append("as \(subText) to \(supText)")
            } else {
                parts.append("from \(subText) to \(supText)")
            }
        } else if let sub {
            let subText = renderExpr(sub)
            if name == "the limit" {
                parts.append("as \(subText)")
            } else {
                parts.append("over \(subText)")
            }
        } else if let sup {
            parts.append("to \(renderExpr(sup))")
        }
        parts.append("of")
        return parts.joined(separator: " ")
    }

    private static func renderSuperscript(_ sup: Expr) -> String {
        if sup == .op("plus") {
            return "plus"
        }
        if sup == .op("minus") {
            return "minus"
        }
        if sup == .op("times") {
            return "star"
        }
        if case .atom(let s, _) = sup {
            switch s {
            case "2": return "squared"
            case "3": return "cubed"
            case "prime": return "prime"
            case "dagger": return "superscript dagger"
            case "double dagger": return "superscript double dagger"
            case "transpose": return "transpose"
            default: break
            }
        }
        let text = renderExpr(sup)
        if text.isEmpty { return "" }
        if text == "plus" { return "plus" }
        if text == "minus" { return "minus" }
        if text == "2" { return "squared" }
        if text == "3" { return "cubed" }
        return "to the power \(text)"
    }

    private static func isSimpleAtom(_ expr: Expr) -> Bool {
        switch expr {
        case .atom(let s, _):
            return !s.contains(" ") && s.count <= 8
        case .textContent(let s):
            return !s.contains(" ") && s.count <= 8
        case .group(let items):
            return items.count == 1 && isSimpleAtom(items[0])
        default:
            return false
        }
    }

    private static func sanitizeOutput(_ raw: String) -> String {
        var s = raw
        // Guarantee forbidden LaTeX syntax characters never survive
        for ch in ["\\", "{", "}", "_", "^"] {
            s = s.replacingOccurrences(of: ch, with: " ")
        }
        s = s.replacingOccurrences(of: #"\s+([,;:])"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #",{2,}"#, with: ",", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[ \t\r\n]+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
