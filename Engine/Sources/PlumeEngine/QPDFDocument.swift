import CQPDF
import Foundation

/// A PDF opened with the qpdf C API (qpdf-c.h, qpdfjob-c.h, qpdf 12.4.4).
///
/// A `qpdf_data` is not thread-safe, so this class is not `Sendable`: it is created, used and released inside one
/// function call and never crosses a task. Two ways to open a file:
/// - `QPDFDocument(reading:)`: plain `qpdf_read`, for checks (password, restrictions, signature);
/// - `QPDFDocument(job:)`: the first stage of a qpdfjob (`qpdfjob_create_qpdf`), so that objects can be edited
///   before `write()` runs the second stage (`qpdfjob_write_qpdf`) with the job's lossless options.
///
/// Error handling follows « ERROR HANDLING » in qpdf-c.h: errors are silenced (not printed) and checked with
/// `qpdf_has_error` after the calls that can fail; `takeError()` clears the pending error, so `qpdf_cleanup` never
/// warns about an unhandled one. Buffers from `qpdf_oh_get_stream_data` are freed with `qpdf_oh_free_buffer` on
/// every path.
///
/// Both ways collect the warnings qpdf issued while opening the file (`readWarnings`): qpdf repairs a damaged file
/// as it reads it (a broken cross-reference table is rebuilt, `QPDF::reconstruct_xref`) and says so with warnings,
/// so a non-empty list means « damaged but repaired » (`CompressionReport.repaired`).
final class QPDFDocument {
    let qpdf: qpdf_data
    private let job: qpdfjob_handle?
    /// The warnings qpdf issued while opening the file (at most 20), consumed from the `qpdf_data` at that point.
    let readWarnings: [String]

    /// The version of the linked qpdf library.
    static var libraryVersion: String {
        guard let version = qpdf_get_qpdf_version() else { return "unknown" }
        return String(cString: version)
    }

    /// Opens `url` without a password. Throws `.passwordRequired` when qpdf needs a password, `.unreadable` when it
    /// cannot read the file (not a PDF, or too damaged to be repaired).
    init(reading url: URL) throws {
        var handle: qpdf_data? = qpdf_init()
        guard let qpdf = handle else {
            throw PlumeError.engine("qpdf_init failed")
        }
        qpdf_silence_errors(qpdf)
        // Warnings stay available through qpdf_next_warning; they are only not printed to stderr (qpdf-c.h).
        qpdf_set_suppress_warnings(qpdf, 1)
        _ = url.withUnsafeFileSystemRepresentation { path in
            qpdf_read(qpdf, path, nil)
        }
        if qpdf_has_error(qpdf) != 0 {
            let error = qpdf_get_error(qpdf)
            let isPassword = qpdf_get_error_code(qpdf, error) == qpdf_e_password
            let text = qpdf_get_error_full_text(qpdf, error).map { String(cString: $0) } ?? "unknown qpdf error"
            qpdf_cleanup(&handle)
            throw isPassword ? PlumeError.passwordRequired : PlumeError.unreadable(text)
        }
        self.qpdf = qpdf
        self.job = nil
        self.readWarnings = Self.drainWarnings(qpdf)
    }

    /// Runs the first stage of a qpdf job described by `json` (qpdf's job JSON). The input file and the output file
    /// are named in the JSON.
    init(job json: String) throws {
        var handle: qpdfjob_handle? = qpdfjob_init()
        guard let job = handle else {
            throw PlumeError.engine("qpdfjob_init failed")
        }
        guard qpdfjob_initialize_from_json(job, json) == 0 else {
            qpdfjob_cleanup(&handle)
            throw PlumeError.engine("the qpdf job was refused")
        }
        guard let qpdf = qpdfjob_create_qpdf(job) else {
            qpdfjob_cleanup(&handle)
            throw PlumeError.unreadable("qpdf could not open the file")
        }
        qpdf_silence_errors(qpdf)
        self.qpdf = qpdf
        self.job = job
        // The job's first stage has read the file: its warnings are the read warnings. Consuming them here means
        // `write()` only reports the warnings issued afterwards (QPDFJob::writeQPDF checks QPDF::anyWarnings).
        self.readWarnings = Self.drainWarnings(qpdf)
    }

    deinit {
        _ = takeError()
        var handle: qpdf_data? = qpdf
        qpdf_cleanup(&handle)
        if let job {
            var jobHandle: qpdfjob_handle? = job
            qpdfjob_cleanup(&jobHandle)
        }
    }

    /// The job JSON of the lossless clean-up: object streams, Flate streams recompressed at level 9, a
    /// deterministic /ID. Keys checked against `qpdf --job-json-help` (qpdf 12.4.4).
    static func cleanupJob(input: URL, output: URL) throws -> String {
        let job: [String: String] = [
            "inputFile": input.path(percentEncoded: false),
            "outputFile": output.path(percentEncoded: false),
            "objectStreams": "generate",
            "recompressFlate": "",
            "compressionLevel": "9",
            "deterministicId": "",
        ]
        let data = try JSONSerialization.data(withJSONObject: job, options: [.sortedKeys, .withoutEscapingSlashes])
        guard let json = String(data: data, encoding: .utf8) else {
            throw PlumeError.engine("the qpdf job could not be encoded")
        }
        return json
    }

    /// Second stage of the job: writes the output file with the job's options. Returns true when qpdf reported
    /// warnings (exit code 3, output written). Exit codes: qpdf_exit_code_e in Constants.h.
    func write() throws -> Bool {
        guard let job else {
            throw PlumeError.engine("this document was not opened by a qpdf job")
        }
        let exitCode = qpdfjob_write_qpdf(job, qpdf)
        switch exitCode {
        case 0: return false
        case 3: return true
        default: throw PlumeError.engine("qpdf exited with code \(exitCode)")
        }
    }

    // MARK: Errors and warnings

    /// The pending error's text, which is then cleared; nil when there is none.
    func takeError() -> String? {
        guard qpdf_has_error(qpdf) != 0 else { return nil }
        let error = qpdf_get_error(qpdf)
        return qpdf_get_error_full_text(qpdf, error).map { String(cString: $0) } ?? "unknown qpdf error"
    }

    /// Throws `.engine` with the pending error, if any.
    func check(_ context: @autoclosure () -> String) throws {
        if let text = takeError() {
            throw PlumeError.engine("\(context()): \(text)")
        }
    }

    /// The warnings qpdf has collected so far (at most `limit`); they are consumed.
    func takeWarnings(limit: Int = 20) -> [String] {
        Self.drainWarnings(qpdf, limit: limit)
    }

    /// Consumes every pending warning of `qpdf` and returns the text of the first `limit`.
    private static func drainWarnings(_ qpdf: qpdf_data, limit: Int = 20) -> [String] {
        var warnings: [String] = []
        while qpdf_more_warnings(qpdf) != 0 {
            let warning = qpdf_next_warning(qpdf)
            if warnings.count < limit {
                warnings.append(qpdf_get_error_full_text(qpdf, warning).map { String(cString: $0) } ?? "qpdf warning")
            }
        }
        return warnings
    }

    var isEncrypted: Bool { qpdf_is_encrypted(qpdf) != 0 }

    // MARK: Objects

    var root: qpdf_oh { qpdf_get_root(qpdf) }

    /// The number of pages, or nil when the page tree cannot be read.
    var pageCount: Int? {
        let count = qpdf_get_num_pages(qpdf)
        if takeError() != nil || count < 0 { return nil }
        return Int(count)
    }

    func page(_ index: Int) -> qpdf_oh {
        qpdf_get_page_n(qpdf, index)
    }

    func object(id: Int32, generation: Int32) -> qpdf_oh {
        qpdf_get_object_by_id(qpdf, id, generation)
    }

    /// Object number and generation; (0, 0) for a direct object.
    func objectID(_ handle: qpdf_oh) -> ObjectID {
        ObjectID(number: qpdf_oh_get_object_id(qpdf, handle), generation: qpdf_oh_get_generation(qpdf, handle))
    }

    func isDictionary(_ handle: qpdf_oh) -> Bool { qpdf_oh_is_dictionary(qpdf, handle) != 0 }
    func isStream(_ handle: qpdf_oh) -> Bool { qpdf_oh_is_stream(qpdf, handle) != 0 }
    func isArray(_ handle: qpdf_oh) -> Bool { qpdf_oh_is_array(qpdf, handle) != 0 }

    /// The dictionary of a stream, or the object itself when it is a dictionary; nil otherwise.
    func dictionary(_ handle: qpdf_oh) -> qpdf_oh? {
        if isStream(handle) { return qpdf_oh_get_dict(qpdf, handle) }
        if isDictionary(handle) { return handle }
        return nil
    }

    /// The value of `key` (with its leading slash, for example "/Width") in a dictionary or a stream's dictionary;
    /// nil when the object has no dictionary, the key is absent or its value is null. References are resolved.
    func value(_ handle: qpdf_oh, _ key: String) -> qpdf_oh? {
        guard let dict = dictionary(handle), qpdf_oh_has_key(qpdf, dict, key) != 0 else { return nil }
        let value = qpdf_oh_get_key(qpdf, dict, key)
        if takeError() != nil || qpdf_oh_is_null(qpdf, value) != 0 { return nil }
        return value
    }

    func hasKey(_ handle: qpdf_oh, _ key: String) -> Bool {
        value(handle, key) != nil
    }

    /// An integer value (nil for a real or any other type).
    func int(_ handle: qpdf_oh?) -> Int? {
        guard let handle, qpdf_oh_is_integer(qpdf, handle) != 0 else { return nil }
        var result: Int64 = 0
        guard qpdf_oh_get_value_as_longlong(qpdf, handle, &result) != 0 else { return nil }
        return Int(exactly: result)
    }

    /// An integer or real value.
    func number(_ handle: qpdf_oh?) -> Double? {
        guard let handle else { return nil }
        var result = 0.0
        guard qpdf_oh_get_value_as_number(qpdf, handle, &result) != 0 else { return nil }
        return result
    }

    func bool(_ handle: qpdf_oh?) -> Bool? {
        guard let handle else { return nil }
        var result: QPDF_BOOL = 0
        guard qpdf_oh_get_value_as_bool(qpdf, handle, &result) != 0 else { return nil }
        return result != 0
    }

    /// A name with its leading slash ("/DCTDecode"), or nil when the object is not a name.
    func name(_ handle: qpdf_oh?) -> String? {
        guard let handle, qpdf_oh_is_name(qpdf, handle) != 0, let name = qpdf_oh_get_name(qpdf, handle) else {
            return nil
        }
        return String(cString: name)
    }

    func arrayItems(_ handle: qpdf_oh?) -> [qpdf_oh] {
        guard let handle, isArray(handle) else { return [] }
        let count = qpdf_oh_get_array_n_items(qpdf, handle)
        guard count > 0 else { return [] }
        return (0..<count).map { qpdf_oh_get_array_item(qpdf, handle, $0) }
    }

    /// All keys of a dictionary. The C iterator state lives in the `qpdf_data` and cannot be nested, so the keys
    /// are collected before the caller looks at any value.
    func keys(_ handle: qpdf_oh) -> [String] {
        guard let dict = dictionary(handle) else { return [] }
        var keys: [String] = []
        qpdf_oh_begin_dict_key_iter(qpdf, dict)
        while qpdf_oh_dict_more_keys(qpdf) != 0 {
            if let key = qpdf_oh_dict_next_key(qpdf) {
                keys.append(String(cString: key))
            }
        }
        _ = takeError()
        return keys
    }

    /// Looks `key` up on `node`, then on its /Parent chain (inheritable page attributes: /Resources, /MediaBox,
    /// /CropBox). The chain is bounded, so a damaged tree with a /Parent cycle cannot loop.
    func inherited(_ node: qpdf_oh, _ key: String, maxDepth: Int = 64) -> qpdf_oh? {
        var current = node
        for _ in 0..<maxDepth {
            if let found = value(current, key) { return found }
            guard let parent = value(current, "/Parent") else { return nil }
            current = parent
        }
        return nil
    }

    /// Releases every object handle (the objects stay in the document). Handles held by the caller become invalid.
    func releaseHandles() {
        qpdf_oh_release_all(qpdf)
    }

    // MARK: Streams

    /// The stream's data: raw with `qpdf_dl_none`, otherwise decoded up to `level`. Throws `.engine` when qpdf
    /// cannot read it. The qpdf buffer is copied and freed before returning.
    func streamData(_ stream: qpdf_oh, level: qpdf_stream_decode_level_e) throws -> (data: Data, filtered: Bool) {
        var buffer: UnsafeMutablePointer<UInt8>?
        var length = 0
        var filtered: QPDF_BOOL = 0
        defer { qpdf_oh_free_buffer(&buffer) }
        _ = qpdf_oh_get_stream_data(qpdf, stream, level, &filtered, &buffer, &length)
        try check("stream data")
        guard let bytes = buffer else { return (Data(), filtered != 0) }
        return (Data(bytes: bytes, count: length), filtered != 0)
    }

    /// Replaces the stream's data with JPEG bytes: /Filter /DCTDecode, no /DecodeParms, no /DL (the decoded length
    /// hint of the old data).
    func replaceWithJPEG(_ stream: qpdf_oh, data: Data) throws {
        guard !data.isEmpty else { throw PlumeError.engine("empty image data") }
        let filter = qpdf_oh_new_name(qpdf, "/DCTDecode")
        let parms = qpdf_oh_new_null(qpdf)
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            qpdf_oh_replace_stream_data(qpdf, stream, bytes.baseAddress, bytes.count, filter, parms)
        }
        try check("replace stream data")
        if let dict = dictionary(stream) {
            qpdf_oh_remove_key(qpdf, dict, "/DecodeParms")
            try check("remove /DecodeParms")
            qpdf_oh_remove_key(qpdf, dict, "/DL")
            try check("remove /DL")
        }
    }

    /// Replaces the stream's data with unfiltered samples: no /Filter, no /DecodeParms, no /DL. The samples are not
    /// written raw: the job leaves qpdf's stream compression on (no `compressStreams` key, so QPDFWriter's default
    /// `compress_streams` true, qpdf 12.4.4 QPDFWriter_private.hh), and a modified stream without a filter is then
    /// Flate-encoded on write (`QPDFWriter::will_filter_stream`, `qpdf_ef_compress`).
    func replaceWithSamples(_ stream: qpdf_oh, data: Data) throws {
        guard !data.isEmpty else { throw PlumeError.engine("empty sample data") }
        let filter = qpdf_oh_new_null(qpdf)
        let parms = qpdf_oh_new_null(qpdf)
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            qpdf_oh_replace_stream_data(qpdf, stream, bytes.baseAddress, bytes.count, filter, parms)
        }
        try check("replace stream data")
        if let dict = dictionary(stream) {
            for key in ["/Filter", "/DecodeParms", "/DL"] {
                qpdf_oh_remove_key(qpdf, dict, key)
                try check("remove \(key)")
            }
        }
    }

    func setInt(_ handle: qpdf_oh, _ key: String, _ value: Int) throws {
        guard let dict = dictionary(handle) else { throw PlumeError.engine("no dictionary for \(key)") }
        qpdf_oh_replace_key(qpdf, dict, key, qpdf_oh_new_integer(qpdf, Int64(value)))
        try check("set \(key)")
    }

    func removeKey(_ handle: qpdf_oh, _ key: String) throws {
        guard let dict = dictionary(handle) else { return }
        qpdf_oh_remove_key(qpdf, dict, key)
        try check("remove \(key)")
    }

    // MARK: Signatures

    /// True when the document carries a digital signature that a rewrite would break (ISO 32000-1, 12.7.4.5 and
    /// 12.8): a signature field (/FT /Sig, inherited through /Parent) whose /V is a signature dictionary, a
    /// certification signature (/Perms /DocMDP), or usage rights (/Perms /UR3, « Reader extensions », which are also
    /// signed and become invalid when the file is rewritten). /SigFlags alone is not enough: its bit 1
    /// (SignaturesExist) only says that a signature field exists, which may still be empty (not signed yet). The field
    /// tree walk is bounded and keeps a visited set, so cycles in a damaged file cannot loop.
    var isSigned: Bool {
        let catalog = root
        if let perms = value(catalog, "/Perms"), hasKey(perms, "/DocMDP") || hasKey(perms, "/UR3") {
            return true
        }
        guard let form = value(catalog, "/AcroForm") else { return false }
        struct Pending {
            var field: qpdf_oh
            var inheritedType: String?
        }
        var stack = arrayItems(value(form, "/Fields")).map { Pending(field: $0, inheritedType: nil) }
        var visited = Set<ObjectID>()
        var steps = 0
        while let pending = stack.popLast(), steps < 10_000 {
            steps += 1
            let field = pending.field
            guard isDictionary(field) else { continue }
            let id = objectID(field)
            if id.number != 0 {
                guard visited.insert(id).inserted else { continue }
            }
            let type = name(value(field, "/FT")) ?? pending.inheritedType
            if type == "/Sig", let signature = value(field, "/V"), isDictionary(signature) {
                return true
            }
            for kid in arrayItems(value(field, "/Kids")) {
                stack.append(Pending(field: kid, inheritedType: type))
            }
        }
        return false
    }
}

/// An indirect object's number and generation.
struct ObjectID: Hashable, Sendable {
    var number: Int32
    var generation: Int32
}

/// Checks run before any engine touches a file (product decision P5).
public enum PDFPreflight {
    /// What the checks found on a file that may be compressed.
    public struct Result: Equatable, Sendable {
        /// qpdf issued warnings while reading the file: it is damaged, and qpdf repaired it as it read it.
        public var repaired: Bool
        /// The first read warnings (at most 20), for reports.
        public var warnings: [String]
    }

    /// Throws `.passwordRequired` when the file needs a password, `.restricted` when it opens without one but is
    /// encrypted (usually with restrictions), `.signed` when it carries a digital signature, `.unreadable` when
    /// qpdf cannot read it (not a PDF, or too damaged to be repaired).
    @discardableResult
    public static func check(_ input: URL) throws -> Result {
        let document = try QPDFDocument(reading: input)
        if document.isEncrypted {
            throw PlumeError.restricted
        }
        if document.isSigned {
            throw PlumeError.signed
        }
        return Result(repaired: !document.readWarnings.isEmpty, warnings: document.readWarnings)
    }
}
