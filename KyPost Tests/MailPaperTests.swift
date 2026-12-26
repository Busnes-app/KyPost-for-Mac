//
//  MailPaperTests.swift
//  KyPost Tests
//

import Foundation
import Testing
@testable import KyPost

@Suite struct MailPaperTests {
    private func paper(_ html: String) -> String? {
        MailPaper(html: html).map { "\($0.ground) \($0.ink)" }
    }

    @Test(arguments: [
        "<p>Plain words</p>",
        "<p style=\"font-size:14px; border-color:red\">No colour</p>",
        "<p style=\"color:inherit; background:transparent\">Not a choice</p>",
        "<p style=\"background:url(x.png) no-repeat\">A picture is no colour</p>",
        "<!-- <p style=\"color:red\"> --><p>Comment</p>",
        "<title><p style=\"color:red\"></title><p>Raw text</p>",
        "<p title='style=\"color:red\"'>In another attribute</p>",
        "<style>p{font-size:14px}</style><p>x</p>",
        "<p style=\"color:red",
    ])
    func aMessageWithoutColoursKeepsTheTheme(_ html: String) {
        #expect(paper(html) == nil)
    }

    @Test(arguments: [
        "<p style=\"color:#333\">x</p>",
        "<P STYLE='COLOR : RED !important'>x</P>",
        "<td bgcolor=#eeeeee>x</td>",
        "<font color=\"navy\">x</font>",
        "<p style=\"font-family:&quot;Arial&quot;;color:rgb(1,2,3)\">x</p>",
        "<style><!-- .a{background:#fafafa} --></style><p>x</p>",
        "<p style=\"/* a; */ background-color:hsl(1,2%,3%)\">x</p>",
        "<img alt=\"a > b\"><p style=\"color:red\">x</p>",
    ])
    func aMessageWithColoursGetsWhitePaper(_ html: String) {
        #expect(paper(html) == "#ffffff #111111")
    }

    @Test func theBodysPairIsKept() {
        #expect(paper("<body style=\"background:#101018;color:#eee\">x") == "#101018 #eee")
        #expect(paper("<body bgcolor=\"101018\" text=\"EEEEEE\">x") == "#101018 #eeeeee")
        #expect(paper("<body bgcolor=\"#101018\"><body bgcolor=\"#fff\" text=\"white\">x") == "#101018 white")
    }

    @Test func theBodysInkFallsBackTogetherWithItsPage() {
        #expect(paper("<body style=\"color:#fff\">x") == "#ffffff #111111")
        #expect(paper("<body style=\"color:#fff;background:rgba(0,0,0,.5)\">x") == "#ffffff #111111")
        #expect(paper("<body style=\"color:#fff;background:#0008\">x") == "#ffffff #111111")
        // A page set in <style> is one of its own, and takes over.
        let styled = MailPaper(html: "<style>html,body{background:#111}</style><body style=\"color:#fff\">x")
        #expect(styled?.pageInStyle == true)
        #expect(styled?.ink == "#fff")
    }

    @Test func onlyAColourReachesTheReadersStyle() {
        let hostile = "<body style=\"background:#fff}</style><script>;color:red;}*{x:url(https://a.example)\" bgcolor=\"red;}</style>\">x"
        let paper = MailPaper(html: hostile)
        #expect(paper?.ground == "#fff")
        #expect(paper?.ink == "red")
        let head = readerDocument(hostile, ink: "#1", ground: "#2", link: "#3").components(separatedBy: "</head>")[0]
        #expect(!head.contains("a.example"))
        #expect(!head.contains("<script"))
    }

    @Test func thePairIsHeldUnlessThePageIsTheMessagesOwn() {
        func css(_ html: String) -> String {
            readerDocument(html, ink: "#0a0a0a", ground: "#fafafa", link: "#0000aa").components(separatedBy: "</head>")[0]
        }
        #expect(css("<body style=\"color:#fff\">x").contains(" color: #111111 !important;"))
        #expect(css("<style>body{background:#111}</style><p>x").contains(" color: #111111;"))
        let plain = css("<p>x</p>")
        #expect(plain.contains("color: #0a0a0a;"))
        #expect(plain.contains("background-color: #fafafa;"))
        #expect(plain.contains("a { color: #0000aa;"))
        // The message's own layout stays: nothing here touches its tables.
        #expect(!plain.contains("table"))
    }

    // MARK: The banner

    @Test(arguments: [
        "<p>Words</p>",
        "<a href=\"https://shop.example/\">A link</a>",
        "<map><area href=\"https://shop.example/\"></map>",
        "<img src=\"data:image/png;base64,AAAA\">",
        "<img src=\"cid:logo\"><img src=\"\"><img alt=\"https://shop.example/\">",
        "<p style=\"background:url('data:image/png;base64,AAAA')\">x</p>",
        "<!-- <img src=\"https://shop.example/a.png\"> -->",
        "https://shop.example/a.png",
        "<svg><use href=\"#a\"/></svg>",
    ])
    func aMessageWithNothingToLoadShowsNoBanner(_ html: String) {
        #expect(!refersToRemoteContent(readerDocument(html, ink: "#111", ground: "#fff", link: "#00f")))
    }

    @Test(arguments: [
        "<img src=\"https://shop.example/a.png\">",
        "<IMG SRC=//shop.example/a.png>",
        "<img src=\" http:shop.example/a.png\">",
        "<img src=\"&#104;ttps://shop.example/a.png\">",
        "<img src=\"cid:a\" srcset=\"https://shop.example/a.png 2x\">",
        "<td background=\"https://shop.example/a.png\">",
        "<p style=\"background:URL( &quot;https://shop.example/a.png&quot; )\">",
        "<p style=\"background:url(data:image/png;base64,AA),url(https://shop.example/a.png)\">",
        "<style>@import 'https://shop.example/a.css';</style>",
        "<style>@font-face{src:url(https://shop.example/a.woff)}</style>",
        "<style>p{background:\\75rl(https://shop.example/a.png)}</style>",
        "<link rel=stylesheet href=\"https://shop.example/a.css\">",
        "<video poster=\"https://shop.example/a.png\"></video>",
        "<object data=\"https://shop.example/a\"></object>",
        "<iframe srcdoc=\"&lt;img src=https://shop.example/a.png&gt;\"></iframe>",
        "<svg><image xlink:href=\"https://shop.example/a.png\"/><image href=\"https://shop.example/a.png\"/></svg>",
        "<!--><img src=\"https://shop.example/a.png\">",
    ])
    func remoteContentShowsTheBanner(_ html: String) {
        #expect(refersToRemoteContent(readerDocument(html, ink: "#111", ground: "#fff", link: "#00f")))
    }

    // MARK: Cost

    /// Half a megabyte each. The limit is far above what one pass takes, and
    /// far below what a quadratic one would.
    @Test(arguments: ["<", "<a ", "<!--", "<!", "<style>", "<style>/*", "<p a='", "<p style=\"color:/*\">", "</style", "{body", "a=", "<p style=\"color:a a a(\">"])
    func hostileMarkupIsReadInOnePass(_ piece: String) {
        let html = String(repeating: piece, count: 500_000 / piece.utf8.count)
        let took = ContinuousClock().measure {
            _ = readerDocument(html, ink: "#111", ground: "#fff", link: "#00f")
            _ = refersToRemoteContent(html)
            _ = MailPaper(html: "<style>\(html)</style>")
        }
        #expect(took < .seconds(10), "\(piece) took \(took)")
    }
}
