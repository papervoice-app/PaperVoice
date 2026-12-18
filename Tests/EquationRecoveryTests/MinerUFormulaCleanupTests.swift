import Testing
@testable import EquationRecovery

@Suite struct MinerUFormulaCleanupTests {
    private func clean(_ s: String) -> String? { MinerUFormulaCleanup.clean(s) }

    @Test func removesDisplayWrapper() {
        #expect(clean(#"\[ a = b \]"#) == "a=b")
        #expect(clean("$$ a = b $$") == "a=b")
        #expect(clean("\\begin{equation*} a = b \\end{equation*}") == "a=b")
    }

    @Test func tightensFractionsAndScripts() {
        #expect(clean(#"\frac {a} {b}"#) == #"\frac{a}{b}"#)
        #expect(clean(#"p _ {t} (x) = \int p _ {t} (x | x _ {1}) q (x _ {1}) d x _ {1}"#)
            == #"p_{t}(x)=\int p_{t}(x|x_{1})q(x_{1})dx_{1}"#)
        #expect(clean(#"\mathbf {x} _ {t} ^ {2}"#) == #"\mathbf{x}_{t}^{2}"#)
        #expect(clean(#"\sqrt [3] {x}"#) == #"\sqrt[3]{x}"#)
        #expect(clean(#"\begin {array} {c c} a & b \\ c & d \end {array}"#) == #"\begin{array}{cc}a&b\\c&d\end{array}"#)
    }

    @Test func keepsTheSpaceThatSeparatesACommandFromALetter() {
        #expect(clean(#"\alpha x + \beta y"#) == #"\alpha x+\beta y"#)
        #expect(clean(#"x \in A"#) == #"x\in A"#)
        #expect(clean(#"\alpha ( x )"#) == #"\alpha(x)"#)
        #expect(clean(#"a \, b"#) == #"a\,b"#)
        #expect(clean(#"a \ b"#) == #"a\ b"#)
    }

    @Test func keepsSpacesInsideTextGroups() {
        #expect(clean(#"x = 1 \text { if } y > 0"#) == #"x=1\text{ if }y>0"#)
        #expect(clean(#"\text {for all  } x"#) == #"\text{for all }x"#)
        #expect(clean(#"\operatorname {arg max} _ {x}"#) == #"\operatorname{argmax}_{x}"#)
    }

    @Test func removesTagAndLabel() {
        #expect(clean(#"a = b \tag {3.1}"#) == "a=b")
        #expect(clean(#"\[ a = b \tag* {(7)} \]"#) == "a=b")
        #expect(clean(#"a = b \label {eq:x}"#) == "a=b")
    }

    @Test func rewritesBigDelimiters() {
        #expect(clean(#"\big{)} x \Bigg{(}"#) == #"\big)x\Bigg("#)
        #expect(clean(#"\bigl {\{} x \bigr {\}}"#) == #"\bigl\{x\bigr\}"#)
        #expect(clean(#"\Big| x"#) == #"\Big|x"#)
    }

    @Test func rewritesColonEquals() {
        #expect(clean(#"a \coloneqq b"#) == #"a:=b"#)
        #expect(clean(#"a \eqqcolon b"#) == #"a=:b"#)
    }

    @Test func repairsLeftRight() {
        #expect(clean(#"\left( a + b \right)"#) == #"\left(a+b\right)"#)
        #expect(clean(#"\left( a + b"#) == "(a+b")
        #expect(clean(#"a + b \right)"#) == "a+b)")
        #expect(clean(#"\left. a \right| + \left\{ b"#) == #"\left.a\right|+\{b"#)
        #expect(clean(#"\leftarrow a"#) == #"\leftarrow a"#)
    }

    @Test func dropsUnbalancedBraces() {
        #expect(clean(#"\frac {a} {b"#) == #"\frac{a}b"#)
        #expect(clean("a } b") == "ab")
        #expect(clean(#"\{ a \}"#) == #"\{a\}"#)
    }

    @Test func emptyOrNoneIsNil() {
        #expect(clean("") == nil)
        #expect(clean(#"\[ \]"#) == nil)
        #expect(clean("NONE") == nil)
    }

    @Test func realOutputFromTheSpike() {
        let raw = #"\[ \mathrm{d} \mathbf {x} = \sqrt {\frac {\mathrm{d} [ \sigma^ {2} (t) ]}{\mathrm{d} t}} \mathrm{d} \mathbf {w} \]"#
        #expect(clean(raw) == #"\mathrm{d}\mathbf{x}=\sqrt{\frac{\mathrm{d}[\sigma^{2}(t)]}{\mathrm{d}t}}\mathrm{d}\mathbf{w}"#)
    }
}
