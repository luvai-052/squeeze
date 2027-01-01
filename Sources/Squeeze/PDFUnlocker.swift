import AppKit
import PDFKit

/// Removes the password from a PDF, entirely on this Mac: nothing is uploaded. The password
/// is held in memory for one job only. It is never saved or logged, and never put on a
/// command line, where other apps could read it.
enum PDFUnlocker {
    enum Protection { case none, openPassword, permissionsOnly }

    /// Cheap: reads the trailer, not the pages.
    static func protection(of url: URL) -> Protection? {
        guard let doc = CGPDFDocument(url as CFURL) else { return nil }
        if !doc.isEncrypted { return Protection.none }
        return doc.isUnlocked ? .permissionsOnly : .openPassword
    }

    /// Whether `password` may remove the protection: any password that opens the file, or,
    /// for a file that opens without one, the owner password (only it lifts the limits).
    static func accepts(_ url: URL, _ password: String) -> Bool {
        guard let doc = PDFDocument(url: url), doc.isEncrypted else { return false }
        let wasLocked = doc.isLocked
        guard doc.unlock(withPassword: password) else { return false }
        return wasLocked ? doc.permissionsStatus != .none : doc.permissionsStatus == .owner
    }

    static func run(_ input: URL, password: String, _ work: URL) throws -> URL {
        guard let prot = protection(of: input), let pages = CGPDFDocument(input as CFURL)?.numberOfPages
        else { throw OptError("Can't read this PDF") }
        guard prot != .none else { throw OptError("This PDF has no password") }
        guard accepts(input, password) else {
            throw OptError(prot == .openPassword ? "Wrong password" : "That isn't the owner password")
        }
        try JobProgress.check()
        let out = work.appendingPathComponent("unlocked.pdf")
        // Ghostscript writes a fully decrypted file about the size of the original. macOS's own
        // writer either keeps the encryption (saving in place) or, from a fresh document, stores
        // images uncompressed (often 4× larger), so it is only the fallback.
        if let gs = Tools.gs, (try? ghostscript(gs, input, password, out)) != nil, isClean(out, pages: pages) {
            return out
        }
        try? FileManager.default.removeItem(at: out)
        try pdfKit(input, password, out)
        guard isClean(out, pages: pages) else { throw OptError("Couldn't remove the password") }
        return out
    }

    /// Images pass through or stay Flate, colours untouched, no downsampling, pages not turned.
    static let losslessArgs: [String] = ["-q", "-dNOPAUSE", "-dBATCH", "-dSAFER", "-sDEVICE=pdfwrite",
         "-dPassThroughJPEGImages=true", "-dPassThroughJPXImages=true",
         "-sColorConversionStrategy=LeaveColorUnchanged", "-dAutoRotatePages=/None",
         "-r72"]   // see PDFOptimiser: the default 720 breaks soft masks in Preview
        + ["Color", "Gray", "Mono"].map { "-dDownsample\($0)Images=false" }
        + ["Color", "Gray"].flatMap { ["-dAutoFilter\($0)Images=false", "-d\($0)ImageFilter=/FlateEncode"] }

    private static func ghostscript(_ gs: String, _ input: URL, _ password: String, _ out: URL) throws {
        // The password goes in through stdin as an argument file (@/dev/stdin), quoted for
        // Ghostscript's parser, so it never shows up in the process list.
        let quoted = password.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let args = ["@/dev/stdin"] + losslessArgs + ["-sOutputFile=\(out.path)", input.path]
        let r = try Tools.run(gs, args, timeout: 600, stdin: Data("\"-sPDFPassword=\(quoted)\"\n".utf8))
        guard r.status == 0 else { throw OptError("Ghostscript failed") }
    }

    /// Moves the pages into a new, unencrypted document. Links, notes, form fields,
    /// bookmarks and the title come along.
    private static func pdfKit(_ input: URL, _ password: String, _ out: URL) throws {
        guard let src = PDFDocument(url: input), src.unlock(withPassword: password) else { throw OptError("Wrong password") }
        let pages = (0..<src.pageCount).compactMap { src.page(at: $0) }
        let fresh = PDFDocument()
        for p in pages { fresh.insert(p, at: fresh.pageCount) }
        if let outline = src.outlineRoot { fresh.outlineRoot = outline }
        fresh.documentAttributes = src.documentAttributes
        guard fresh.write(to: out) else { throw OptError("Couldn't write the PDF") }
    }

    private static func isClean(_ url: URL, pages: Int) -> Bool {
        guard let doc = CGPDFDocument(url as CFURL) else { return false }
        return !doc.isEncrypted && doc.numberOfPages == pages
    }

    // MARK: - Asking for the password

    /// Asks for each PDF's password, checks it right away (so a typo can be retried), then
    /// starts a job that saves an unlocked copy next to the original.
    static func prompt(_ urls: [URL]) {
        let pdfs = urls.filter { MediaKind.of($0) == .pdf && !$0.isDirectoryOnDisk }
        guard !pdfs.isEmpty else { return }
        NSApp.activate(ignoringOtherApps: true)
        for url in pdfs {
            let name = url.lastPathComponent
            switch protection(of: url) {
            case nil:
                info("Can't read “\(name)”", "It may be damaged, or not a PDF.")
            case .some(.none):
                info("“\(name)” has no password", "It already opens and prints without one.")
            case .some(let prot):
                guard let pw = ask(url, prot) else { continue }
                Engine.shared.removePassword(url, password: pw)
            }
        }
    }

    /// `toEdit`: the pages are opened in the PDF window instead of saved as a copy.
    static func ask(_ url: URL, _ prot: Protection, toEdit: Bool = false) -> String? {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = prot == .openPassword ? "Password" : "Owner password"
        let a = NSAlert()
        a.messageText = toEdit ? "“\(url.lastPathComponent)” has a password" : "Remove the password from “\(url.lastPathComponent)”"
        let base = toEdit
            ? "Enter \(prot == .openPassword ? "the password" : "its owner password") to use its pages. PDFs you save from here won't need it."
            : prot == .openPassword
            ? "Squeeze saves a copy without the password next to it. The original stays as it is."
            : "This PDF opens without a password but limits printing, copying or editing. Enter its owner password to save a copy without the limits."
        a.informativeText = base + "\n\nThis happens on your Mac. Nothing is uploaded, and the password isn't saved."
        a.accessoryView = field
        a.addButton(withTitle: toEdit ? "Open" : "Remove Password")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        while true {
            guard a.runModal() == .alertFirstButtonReturn else { return nil }
            let pw = field.stringValue
            if accepts(url, pw) { return pw }
            a.informativeText = (prot == .openPassword ? "Wrong password. Try again." : "That isn't the owner password. Try again.")
                + "\n\n" + base
            field.stringValue = ""
            a.window.makeFirstResponder(field)
        }
    }

    private static func info(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}
