"""Compares the generated code with the OpenAPI description in the Rust repository.

    python3 Tools/check_spec.py <checkout of anthropic-sdk-rust>

Checks the path, the query and the body fields of each method here. For the types, it writes sample
values and a Swift test that reads them, so run `swift test --filter SpecTests` after it.
"""

import gzip
import json
import re
import sys
from pathlib import Path

import generate

TESTS = generate.PACKAGE / "Tests" / "ClaudeTests"


class Samples:
    """Values that fit a schema. The first one has every field, the others cover the other variants."""

    def __init__(self, schemas):
        self.schemas, self.covered = schemas, set()

    def resolve(self, schema):
        while "$ref" in schema:
            schema = self.schemas[schema["$ref"].rsplit("/", 1)[1]]
        return schema

    def all(self, schema, depth=0):
        ref = schema.get("$ref")
        if ref in self.covered or depth > 30:
            return [self.one(schema)]
        if ref:
            self.covered.add(ref)
        schema = self.resolve(schema)
        variants = schema.get("anyOf") or schema.get("oneOf")
        if variants:
            return [x for v in variants for x in self.all(v, depth + 1)]
        if len(schema.get("allOf", [])) == 1:
            return self.all(schema["allOf"][0], depth + 1)
        properties = {k: v for k, v in schema.get("properties", {}).items() if "x-stainless-only" not in v}
        if properties:
            values = {k: self.all(v, depth + 1) for k, v in properties.items()}
            full = {k: v[0] for k, v in values.items()}
            least = {k: v[0] for k, v in values.items() if k in schema.get("required", []) or "const" in properties[k]}
            return [full, least] + [{**full, k: x} for k, v in values.items() for x in v[1:]]
        if isinstance(schema.get("items"), dict):
            return [[x] for x in self.all(schema["items"], depth + 1)]
        if isinstance(schema.get("additionalProperties"), dict):
            return [{"key": x} for x in self.all(schema["additionalProperties"], depth + 1)]
        return [self.one(schema)]

    def one(self, schema, depth=0):
        schema = self.resolve(schema)
        if "const" in schema:
            return schema["const"]
        if schema.get("enum"):
            return schema["enum"][0]
        for key in ("anyOf", "oneOf", "allOf"):
            if schema.get(key):
                # The last variant is often `null`, which ends recursive types.
                return self.one(schema[key][-1 if depth > 6 and key != "allOf" else 0], depth + 1)
        kind = schema.get("type")
        if isinstance(kind, list):
            kind = kind[0]
        if kind == "object" or "properties" in schema:
            needed = schema.get("required", [])
            return {k: self.one(v, depth + 1) for k, v in schema.get("properties", {}).items()
                    if (k in needed or "const" in v or depth < 4) and "x-stainless-only" not in v}
        if kind == "array":
            return [self.one(schema["items"], depth + 1)] if depth < 8 and schema.get("items") else []
        if kind == "string":
            return {"date-time": "2026-12-17T09:30:00Z", "date": "2026-12-17"}.get(schema.get("format"), "text")
        return {"integer": 3, "number": 0.5, "boolean": True, "null": None}.get(kind, {"any": [1, "value"]})


def main(checkout):
    with gzip.open(Path(checkout) / "scripts" / "mock-spec.json.gz") as file:
        spec = json.load(file)
    generator = generate.main(checkout)
    samples = Samples(spec["components"]["schemas"])
    operations = {(m.upper(), re.sub(r"\{\w+\}", "{}", p)): o
                  for p, all_ in spec["paths"].items() for m, o in all_.items() if isinstance(o, dict)}
    problems, seen, registry, lines = [], set(), [], []

    def add(label, type_, schema):
        registry.append((label, type_))
        lines.extend(json.dumps({"label": label, "value": v}, ensure_ascii=False) for v in samples.all(schema))

    for r in generator.resources:
        for m in r.methods:
            t = generator.names.find(m.params, r.module)
            swift = generator.emit_struct(t)
            verb, path = re.search(r'APIRequest\("(\w+)", "(.*)"\)\n', swift).groups()
            path = re.sub(r"\\\(try APIRequest\.segment\(.*?\)\)", "{}", path)
            key = verb, path
            label = f"{verb} {path}"
            operation = operations.get(key)
            if not operation:
                problems.append(f"{label}: not in the description")
                continue
            if key in seen:
                continue
            seen.add(key)
            wanted = {p["name"].removesuffix("[]") for p in operation.get("parameters", []) if p["in"] == "query"}
            sent = {q.removesuffix("[]") for q in re.findall(r'addQuery\("([^"]+)"', swift)}
            # The packages always send `beta=true`, and it has no parameter.
            if wanted - sent - {"beta"} or sent - wanted:
                problems.append(f"{label}: query differs, missing {sorted(wanted - sent - {'beta'})}, extra {sorted(sent - wanted)}")
            body = samples.resolve(operation.get("requestBody", {}).get("content", {}).get("application/json", {}).get("schema", {}))
            fields = {f.attrs.get("rename", f.name): f for f in t.fields}
            for name, schema in body.get("properties", {}).items():
                if "x-stainless-only" in schema:
                    continue  # The official SDKs leave it out on purpose.
                if name in fields:
                    type_ = generator.type(fields[name].type, t.module).rstrip("?")
                    add(f"{label} body.{name}", type_, schema)
                elif name != "stream":
                    problems.append(f"{label}: no body field {name}")
            content = next(v for k, v in operation["responses"].items() if k[0] == "2").get("content", {})
            schema = content.get("application/json", {}).get("schema")
            if schema and m.call in ("json", "page"):
                inner = re.sub(r"^Page<(.*)>$", r"\1", m.returns)
                if m.call == "page":
                    schema = samples.resolve(schema)["properties"]["data"]["items"]
                add(f"{label} reply", generator.type(inner, r.module), schema)
    for key in sorted(set(operations) - seen):
        legacy = operations[key].get("deprecated") or "legacy" in operations[key].get("description", "").lower()
        if not legacy:
            problems.append(f"{key[0]} {key[1]}: no method")

    (generate.PACKAGE / ".build").mkdir(exist_ok=True)
    (generate.PACKAGE / ".build" / "spec-samples.jsonl").write_text("\n".join(lines))
    (TESTS / "SpecTypes.swift").write_text(
        "// Generated by Tools/check_spec.py. Do not edit.\n\nimport Claude\nimport ClaudeAdmin\nimport ClaudeAgents\n\n"
        "let specTypes: [(String, any JSONConvertible.Type)] = [\n"
        + "".join(f"    ({json.dumps(label)}, {type_}.self),\n" for label, type_ in registry) + "]\n")
    print(f"{len(seen)} operations, {len(registry)} types, {len(lines)} samples, {len(problems)} problems")
    print(*problems, sep="\n")


if __name__ == "__main__":
    main(*sys.argv[1:])
