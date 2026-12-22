"""A tiny PDF writer (stdlib only) for the corpus objects that reportlab cannot write: odd colour spaces, masks,
/Decode arrays, shared images and Form XObjects (including one that references itself).

Objects are numbered in the order they are added; ``ref(n)`` is an indirect reference. Values are Python objects:
``Name("X")``, ``int`` / ``float``, ``str`` (written as a literal string), ``list``, ``dict`` (keys are names), ``Ref``,
``Raw`` (written as is), ``bool`` and ``None``.
"""
import zlib


class Name(str):
    """A PDF name, written ``/Value``."""


class Ref:
    def __init__(self, num):
        self.num = num


class Raw(str):
    """A token written verbatim (an operator, a hex string…)."""


def _string(s):
    out = s.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
    return "(" + out + ")"


def serialise(v):
    if isinstance(v, Ref):
        return "%d 0 R" % v.num
    if isinstance(v, Name):
        return "/" + v
    if isinstance(v, Raw):
        return str(v)
    if isinstance(v, bool):
        return "true" if v else "false"
    if v is None:
        return "null"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return ("%.4f" % v).rstrip("0").rstrip(".")
    if isinstance(v, str):
        return _string(v)
    if isinstance(v, (list, tuple)):
        return "[" + " ".join(serialise(x) for x in v) + "]"
    if isinstance(v, dict):
        return "<<" + " ".join("/%s %s" % (k, serialise(x)) for k, x in v.items()) + ">>"
    raise TypeError("cannot serialise %r" % (v,))


class Writer:
    def __init__(self):
        self.objects = []          # bytes of each object body, None while reserved

    def reserve(self):
        """A number for an object written later (needed for cycles: a Form that names itself)."""
        self.objects.append(None)
        return Ref(len(self.objects))

    def add(self, value, ref=None):
        body = serialise(value).encode("latin-1")
        return self._put(body, ref)

    def add_stream(self, data, dictionary=None, ref=None, compress=True):
        """A stream object; ``compress`` = Flate-encode ``data`` (and set /Filter), False = store it as given (the
        caller sets /Filter when ``data`` is already encoded, for example a JPEG with /DCTDecode)."""
        d = dict(dictionary or {})
        if compress:
            data = zlib.compress(data, 9)
            d["Filter"] = Name("FlateDecode")
        d["Length"] = len(data)
        body = serialise(d).encode("latin-1") + b"\nstream\n" + data + b"\nendstream"
        return self._put(body, ref)

    def _put(self, body, ref):
        if ref is None:
            self.objects.append(body)
            return Ref(len(self.objects))
        if self.objects[ref.num - 1] is not None:
            raise ValueError("object %d already written" % ref.num)
        self.objects[ref.num - 1] = body
        return ref

    def write(self, path, root):
        if any(o is None for o in self.objects):
            raise ValueError("a reserved object was never written")
        out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
        offsets = []
        for i, body in enumerate(self.objects, 1):
            offsets.append(len(out))
            out += b"%d 0 obj\n" % i + body + b"\nendobj\n"
        xref = len(out)
        out += b"xref\n0 %d\n" % (len(self.objects) + 1)
        out += b"0000000000 65535 f \n"
        for off in offsets:
            out += b"%010d 00000 n \n" % off
        trailer = serialise({"Size": len(self.objects) + 1, "Root": root}).encode("latin-1")
        out += b"trailer\n" + trailer + b"\nstartxref\n%d\n%%%%EOF\n" % xref
        with open(path, "wb") as f:
            f.write(bytes(out))
        return len(out)
