"""Reads the type and endpoint definitions out of anthropic-sdk-rust.

The Rust sources are generated and formatted by rustfmt, so reading them line by line is enough.
"""
import re
from dataclasses import dataclass, field
from pathlib import Path


@dataclass
class Field:
    name: str
    type: str
    docs: list
    attrs: dict
    deprecated: str | None = None


@dataclass
class Variant:
    name: str
    payload: str | None
    docs: list
    values: list  # the tags or the string on the wire


@dataclass
class Type:
    name: str
    kind: str  # struct, union, strings, alias
    module: str  # such as beta/messages
    docs: list
    attrs: dict
    fields: list = field(default_factory=list)
    variants: list = field(default_factory=list)
    target: str | None = None
    swift: str = ""


@dataclass
class Method:
    name: str
    params: str
    call: str  # json, page, sse, jsonl, download
    returns: str
    docs: list
    streaming: bool | None


@dataclass
class Resource:
    name: str
    module: str
    docs: list
    children: list = field(default_factory=list)  # (accessor, type name, module)
    methods: list = field(default_factory=list)


def parse_attrs(text):
    """`reply, tag = "text", constant("a" = "b")` as a dictionary."""
    out = {"constants": [], "strings": []}
    token = re.compile(
        r'\s*(?:(constant|optional_constant)\("([^"]*)" = "([^"]*)"\)'
        r'|(order|getter|only)\((?:[^()]|\([^()]*\))*\)'
        r'|(\w+) = "((?:[^"\\]|\\.)*)"|"([^"]*)"|(\w+))\s*,?')
    at = 0
    while at < len(text):
        m = token.match(text, at)
        assert m, f"cannot read attribute {text!r} at {at}"
        if m[1]:
            out["constants"].append((m[2], m[3], m[1] == "optional_constant"))
        elif m[4]:
            out[m[4]] = m[0]
        elif m[5]:
            out[m[5]] = re.sub(r"\\(.)", r"\1", m[6])
        elif m[7] is not None:
            out["strings"].append(m[7])
        else:
            out[m[8]] = True
        at = m.end()
    return out


def module_of(path, root):
    parts = list(path.relative_to(root).with_suffix("").parts)
    return "/".join(parts[:-1] if parts[-1] == "mod" else parts)


def read_types(root):
    types = []
    for path in sorted(root.rglob("*.rs")):
        module = module_of(path, root)
        lines = path.read_text().split("\n")
        docs, attrs, derive = [], [], ""
        i = 0
        while i < len(lines):
            line = lines[i]
            if line.startswith("///"):
                docs.append(line[4:])
            elif line.startswith("#["):
                text = line
                while text.count("[") > text.count("]"):
                    i += 1
                    text += " " + lines[i].strip()
                if text.startswith("#[derive("):
                    derive = text
                elif text.startswith("#[wire("):
                    attrs.append(text[7:-2])
            else:
                m = re.match(r"pub (struct|enum) (\w+) \{(\})?$", line)
                alias = re.match(r"pub type (\w+) = (.+);$", line)
                # Params without a body have no JSON form, and derive nothing of the SDK's.
                if m and (re.search(r"\b(Object|Union|StringEnum)\)", derive) or m[2].endswith("Params")):
                    body = []
                    if not m[3]:
                        while lines[i + 1] != "}":
                            i += 1
                            body.append(lines[i])
                    macro = re.search(r"(Union|StringEnum)\)", derive)
                    kind = {"Union": "union", "StringEnum": "strings"}[macro[1]] if macro else "struct"
                    t = Type(m[2], kind, module, docs, parse_attrs(", ".join(attrs)))
                    (read_fields if kind == "struct" else read_variants)(t, body)
                    types.append(t)
                elif alias:
                    types.append(Type(alias[1], "alias", module, docs, {}, target=alias[2]))
                docs, attrs, derive = [], [], ""
            i += 1
    return types


def joined_attributes(body):
    """Puts each `#[…]` on one line."""
    attribute = ""
    for line in body:
        line = line.strip()
        if attribute or line.startswith("#["):
            attribute = f"{attribute} {line}".strip()
            if not line.endswith("]"):
                continue
            line, attribute = attribute, ""
        yield line


def members(body):
    """Yields (docs, wire attributes, deprecation, declaration) for each member."""
    docs, attrs, deprecated, code = [], [], None, ""
    for line in joined_attributes(body):
        if code or not line.startswith(("///", "#[")):
            code = f"{code} {line}".strip()
            if code.endswith(",") and code.count("<") == code.count(">") and code.count("(") == code.count(")"):
                yield docs, parse_attrs(", ".join(attrs)), deprecated, code[:-1]
                docs, attrs, deprecated, code = [], [], None, ""
        elif line.startswith("///"):
            docs.append(line[4:])
        elif line.startswith("#[wire("):
            attrs.append(line[7:-2])
        elif line.startswith("#[deprecated"):
            note = re.search(r'note = "((?:[^"\\]|\\.)*)"', line)
            deprecated = note[1] if note else "The API deprecates this."
    assert not code, code


def read_fields(t, body):
    for docs, attrs, deprecated, code in members(body):
        m = re.match(r"(pub(?:\(crate\))?) (?:r#)?(\w+): (.+)$", code)
        assert m, (t.name, code)
        if m[2] != "rest" or m[1] == "pub":
            t.fields.append(Field(m[2], m[3], docs, attrs, deprecated))


def read_variants(t, body):
    for docs, attrs, _, code in members(body):
        m = re.match(r"(\w+)(?:\((.+)\))?$", code)
        assert m, (t.name, code)
        if m[2] in ("UnknownVariant", "UnknownValue", "OtherValue"):
            continue
        values = attrs["strings"]
        if t.kind == "strings" and not values:
            found = re.search(r"Wire value: `(.*)`\.", "\n".join(docs))
            assert found, (t.name, code)
            values = [found[1]]
            docs = [d for d in docs if not d.startswith("Wire value:")]
        t.variants.append(Variant(m[1], m[2] and m[2].strip(" ,"), docs, values))


def blocks(text, opening):
    """Yields (match, body) for each top-level block whose first line matches."""
    for m in re.finditer(opening, text, re.M):
        end = text.index("\n}\n", m.end() - 1)
        yield m, text[m.end():end]


def functions(body):
    """Yields (docs, signature, code) of the functions in an impl block."""
    docs, lines, i = [], body.split("\n"), 0
    while i < len(lines):
        line = lines[i]
        if line.startswith("    ///"):
            docs.append(line[8:])
        elif re.match(r"    pub(\(crate\))? (const )?fn ", line):
            code = [line]
            while lines[i] != "    }" and not lines[i].endswith("{}"):
                i += 1
                code.append(lines[i])
            signature, _, rest = " ".join(x.strip() for x in code).partition("{")
            yield docs, signature, rest
            docs = []
        elif not line.startswith("    #"):
            docs = []
        i += 1


def read_requests(root):
    """Maps (module, params name) to the code of its to_request."""
    out = {}
    for path in sorted(root.rglob("*.rs")):
        text = path.read_text()
        for m, body in blocks(text, r"^impl (\w+) \{\n"):
            for _, signature, code in functions(body):
                # Undo rustfmt's line breaks, so that a call always looks the same.
                code = re.sub(r",? \)", ")", code.replace("( ", "("))
                if re.search(r"fn (to|into)_request\(", signature):
                    out[module_of(path, root), m[1]] = code
                if "fn into_form(" in signature:
                    out[module_of(path, root), m[1] + ".form"] = code
    return out


def read_resources(root):
    out = []
    for path in sorted(root.rglob("*.rs")):
        text = path.read_text()
        module = module_of(path, root)
        docs = {m[2]: [x[4:] for x in m[1].splitlines()] for m in re.finditer(
            r"((?:^///.*\n)+)(?:#\[.*\n)*pub struct (\w+) ", text, re.M)}
        for m, body in blocks(text, r"^impl (\w+) \{\n"):
            r = Resource(m[1], module, docs.get(m[1], []))
            for d, signature, code in functions(body):
                call = re.search(r"Call::new_(\w+)", code)
                if call:
                    params = re.search(r"Borrow::<(\w+)>", code) or re.search(
                        r"params: (?:impl Into(?:Params)?<)?([\w:]+)", signature)
                    assert params, (m[1], signature)
                    streaming = re.search(r"to_request\((true|false)\)", code)
                    name = re.search(r"fn (?:r#)?(\w+)", signature)[1]
                    returns = re.search(r"-> Call<(.+)> ?$", signature.strip())[1]
                    r.methods.append(Method(name, params[1].split("::")[-1], call[1], returns, d,
                                            streaming and streaming[1] == "true"))
                else:
                    child = re.search(r"fn (\w+)\(&self\) -> (\w+)", signature)
                    if child and "self.client" in code:
                        r.children.append((child[1], child[2]))
            if r.methods or r.children:
                out.append(r)
    return out
