"""Compares this library with Google's reference implementations.

For every message type and every method of the generated modules, fills a
message with sample values and checks that
- the library decodes the ProtoJSON that Python's protobuf writes, and encodes
  it again to the same JSON, and
- the library turns a request into the same URL, query and body as
  google.api_core's path_template.transcode, as Google's Python clients do.

Usage: check.py <repo> <descriptor set> <harness>...

Each harness is tests/conformance/harness.zig compiled for one generated
module, and named after it. "zig build conformance -Dregenerate" runs this.
"""

import json
import os
import re
import subprocess
import sys
from urllib.parse import urlsplit, parse_qsl, unquote

from google.api import annotations_pb2
from google.api_core import path_template, rest_helpers
from google.protobuf import descriptor, descriptor_pb2, descriptor_pool, json_format, message_factory

FD = descriptor.FieldDescriptor
MAX_DEPTH = 3
SAMPLE_STRING = 'a "quoted" é ✓\n'


def modules(repo):
    text = open(os.path.join(repo, "src/generated/modules.zon")).read()
    for module, path in re.findall(r'\.module = "([^"]+)",\s*\.path = "([^"]+)"', text):
        yield module, path[: -len(".zig")].replace("/", ".")


class Filler:
    """Fills messages with sample values. "variant" picks which oneof member is
    set. With "zeros", it instead sets each field that tracks whether it is set
    to its zero value, or to an empty message, which must still be sent."""

    def __init__(self, pool, variant, zeros=False):
        self.pool = pool
        self.variant = variant
        self.zeros = zeros

    def fill(self, message, depth=0):
        d = message.DESCRIPTOR
        name = d.full_name
        if name in WELL_KNOWN:
            # Raw content needs its content type even among zero values.
            if not self.zeros or name == "google.api.HttpBody":
                WELL_KNOWN[name](self, message)
            return
        chosen = {}
        for oneof in d.oneofs:
            if len(oneof.fields) == 1 and oneof.fields[0].has_presence and getattr(oneof, "is_synthetic", False):
                continue
            chosen[oneof.name] = oneof.fields[self.variant % len(oneof.fields)].name
        for field in d.fields:
            oneof = field.containing_oneof
            if oneof is not None and oneof.name in chosen and chosen[oneof.name] != field.name:
                continue
            self.fill_field(message, field, depth)

    def fill_field(self, message, field, depth):
        if self.zeros:
            if field.is_repeated or not field.has_presence:
                return
            if field.message_type is not None and field.message_type.full_name == "google.api.HttpBody":
                self.fill(getattr(message, field.name), depth + 1)
            elif field.message_type is not None:
                getattr(message, field.name).SetInParent()
            else:
                setattr(message, field.name, ZERO.get(field.type, 0))
            return
        if field.message_type is not None and field.message_type.GetOptions().map_entry:
            if depth >= MAX_DEPTH and field.message_type.fields_by_name["value"].message_type is not None:
                return
            key_field = field.message_type.fields_by_name["key"]
            value_field = field.message_type.fields_by_name["value"]
            target = getattr(message, field.name)
            for i, key in enumerate(self.map_keys(key_field)):
                if value_field.message_type is not None:
                    self.fill(target[key], depth + 1)
                else:
                    target[key] = self.scalar(value_field, i)
            return
        if field.message_type is not None and depth >= MAX_DEPTH:
            return
        if field.is_repeated:
            target = getattr(message, field.name)
            for i in range(2):
                if field.message_type is not None:
                    self.fill(target.add(), depth + 1)
                else:
                    target.append(self.scalar(field, i))
            return
        if field.message_type is not None:
            self.fill(getattr(message, field.name), depth + 1)
        else:
            setattr(message, field.name, self.scalar(field, 0))

    @staticmethod
    def map_keys(field):
        if field.type == FD.TYPE_STRING:
            return ["k1", "k 2"]
        if field.type == FD.TYPE_BOOL:
            return [True, False]
        if field.type in (FD.TYPE_UINT32, FD.TYPE_UINT64, FD.TYPE_FIXED32, FD.TYPE_FIXED64):
            return [1, 4000000000]
        return [-2, 3]

    @staticmethod
    def scalar(field, i):
        t = field.type
        if t == FD.TYPE_STRING:
            return SAMPLE_STRING + str(i)
        if t == FD.TYPE_BYTES:
            return b"\x00\xfb\xff" + bytes([i])
        if t == FD.TYPE_BOOL:
            return True
        if t == FD.TYPE_ENUM:
            values = field.enum_type.values
            return values[-1 - (i % len(values))].number if len(values) > 1 else values[0].number
        if t in (FD.TYPE_DOUBLE,):
            return [0.25, -1.5e300][i % 2]
        if t in (FD.TYPE_FLOAT,):
            return [0.5, -1.25][i % 2]
        if t in (FD.TYPE_INT64, FD.TYPE_SINT64, FD.TYPE_SFIXED64):
            return [9007199254740993, -9007199254740993][i % 2]
        if t in (FD.TYPE_UINT64, FD.TYPE_FIXED64):
            return [18446744073709551615, 9007199254740993][i % 2]
        if t in (FD.TYPE_INT32, FD.TYPE_SINT32, FD.TYPE_SFIXED32):
            return [-7, 2147483647][i % 2]
        if t in (FD.TYPE_UINT32, FD.TYPE_FIXED32):
            return [4000000000, 7][i % 2]
        raise ValueError("unknown field type %d" % t)


ZERO = {FD.TYPE_STRING: "", FD.TYPE_BYTES: b"", FD.TYPE_BOOL: False, FD.TYPE_DOUBLE: 0.0, FD.TYPE_FLOAT: 0.0}


def fill_timestamp(_, m):
    m.seconds, m.nanos = 1700000000, 500000000


def fill_duration(_, m):
    m.seconds, m.nanos = 90, 500000000


def fill_field_mask(_, m):
    m.paths.extend(["display_name", "labels.env"])


def fill_struct(_, m):
    m.update({"k": "v", "n": 1.5, "l": [True, None], "o": {"x": "y"}})


def fill_value(_, m):
    m.struct_value.update({"k": "v"})


def fill_list_value(_, m):
    m.extend(["v", 2.5, None])


def fill_any(filler, m):
    d = filler.pool.FindMessageTypeByName("google.protobuf.Duration")
    inner = message_factory.GetMessageClass(d)(seconds=3)
    m.Pack(inner)


def fill_wrapper(filler, m):
    filler.fill_field(m, m.DESCRIPTOR.fields_by_name["value"], 0)


def fill_empty(_, m):
    pass


def fill_http_body(_, m):
    # The content type goes in a header, so it must be a valid header value.
    # "extensions" are left out: this library's HttpBody does not have them.
    m.content_type = "application/json"
    m.data = b"\x00\xfb\xff"


WELL_KNOWN = {
    "google.protobuf.Timestamp": fill_timestamp,
    "google.protobuf.Duration": fill_duration,
    "google.protobuf.FieldMask": fill_field_mask,
    "google.protobuf.Struct": fill_struct,
    "google.protobuf.Value": fill_value,
    "google.protobuf.ListValue": fill_list_value,
    "google.protobuf.Any": fill_any,
    "google.protobuf.Empty": fill_empty,
    "google.api.HttpBody": fill_http_body,
}
for wrapper in ["Double", "Float", "Int64", "UInt64", "Int32", "UInt32", "Bool", "String", "Bytes"]:
    WELL_KNOWN["google.protobuf.%sValue" % wrapper] = fill_wrapper


def variants(d):
    sizes = [len(o.fields) for o in d.oneofs if not (len(o.fields) == 1 and getattr(o, "is_synthetic", False))]
    return min(max(sizes, default=1), 3)


class Harness:
    def __init__(self, path):
        self.process = subprocess.Popen([path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")

    def ask(self, line):
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        return self.process.stdout.readline().rstrip("\n")

    def list(self):
        self.process.stdin.write("list\n")
        self.process.stdin.flush()
        entries = []
        while True:
            line = self.process.stdout.readline().rstrip("\n")
            if line == "END" or line == "":
                return entries
            entries.append(line.split(" ", 2))

    def close(self):
        self.process.stdin.close()
        self.process.wait()


def same(a, b):
    # With use_integers_for_enums, Python writes google.protobuf.NullValue as 0.
    # ProtoJSON, and this library, write null.
    if (a is None and b == 0) or (a == 0 and b is None):
        return not isinstance(a, bool) and not isinstance(b, bool)
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return float(a) == float(b)
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(same(a[k], b[k]) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return a == b


def same_query(got, want):
    """Compares query parameters, reading numbers as numbers: Python writes a
    zero float as "0.0", this library as "0"."""
    if len(got) != len(want):
        return False
    for (got_key, got_value), (want_key, want_value) in zip(got, want):
        if got_key != want_key:
            return False
        if got_value != want_value and number(got_value) != number(want_value):
            return False
    return True


def number(text):
    try:
        return float(text)
    except ValueError:
        return text


def http_options(rule):
    options = []
    for r in [rule] + list(rule.additional_bindings):
        verb = r.WhichOneof("pattern")
        if verb == "custom":
            options.append({"method": r.custom.kind.lower(), "uri": r.custom.path, "body": r.body or None})
        else:
            options.append({"method": verb, "uri": getattr(r, verb), "body": r.body or None})
    for o in options:
        if o["body"] is None:
            del o["body"]
    return options


PATH_VARIABLE = re.compile(r"\{([^}=]+)(?:=([^}]*))?\}")


def set_path_values(request, uri):
    """Sets each path variable of "uri" to a value that its pattern matches."""
    for field_path, pattern in PATH_VARIABLE.findall(uri):
        pattern = pattern or "*"
        value = "/".join("x1/y2" if s == "**" else ("v1" if s == "*" else s) for s in pattern.split("/"))
        target = request
        parts = field_path.split(".")
        for part in parts[:-1]:
            target = getattr(target, part)
        field = target.DESCRIPTOR.fields_by_name[parts[-1]]
        if field.type == FD.TYPE_STRING:
            setattr(target, parts[-1], value)
        elif field.type == FD.TYPE_ENUM:
            # The zero value means "not set", which a path cannot leave out.
            setattr(target, parts[-1], field.enum_type.values[-1].number)


def drop_path_fields(body, options, url, path):
    if not isinstance(body, dict):
        return
    for option in options:
        if "body" not in option or option["body"] == "*":
            continue
        if path_template.validate(option["uri"], path) is False:
            continue
        prefix = option["body"] + "."
        for field_path, _ in PATH_VARIABLE.findall(option["uri"]):
            if not field_path.startswith(prefix):
                continue
            parts = [json_name(p) for p in field_path[len(prefix):].split(".")]
            target = body
            for part in parts[:-1]:
                target = target.get(part) if isinstance(target, dict) else None
            if isinstance(target, dict):
                target.pop(parts[-1], None)
        return


def raw_body(method, raw, want_body, want_query):
    want = want_body
    if isinstance(want_body, dict) and "contentType" not in want_body:
        for field in method.input_type.fields:
            if field.message_type is not None and field.message_type.full_name == "google.api.HttpBody":
                want = want_body.pop(field.json_name, None)
                for key, value in rest_helpers.flatten_query_params(want_body, strict=True):
                    want_query = sorted(want_query + [(key, str(value))])
                break
    return raw, want, want_query


def enum_path(method, request, path):
    """Python sends an enum in a path by number, this library by name. Both are accepted."""
    rule = method.GetOptions().Extensions[annotations_pb2.http]
    names = {}
    for field_path, _ in PATH_VARIABLE.findall(http_options(rule)[0]["uri"]):
        target_type = request.DESCRIPTOR
        field = None
        for part in field_path.split("."):
            field = target_type.fields_by_name[part]
            target_type = field.message_type
        if field is not None and field.enum_type is not None:
            for value in field.enum_type.values:
                names[value.name] = str(value.number)
    return "/".join(names.get(segment, segment) for segment in path.split("/"))


def json_name(snake):
    head, *rest = snake.split("_")
    return head + "".join(p[:1].upper() + p[1:] for p in rest)


def expected_call(pool, method, request, numbers):
    rule = method.GetOptions().Extensions[annotations_pb2.http]
    options = http_options(rule)
    transcoded = path_template.transcode(options, request)
    body = None
    if "body" in transcoded:
        body = json.loads(json_format.MessageToJson(transcoded["body"], use_integers_for_enums=numbers, descriptor_pool=pool))
    query = json.loads(json_format.MessageToJson(transcoded["query_params"], use_integers_for_enums=numbers, descriptor_pool=pool))
    pairs = rest_helpers.flatten_query_params(query, strict=True)
    return transcoded["method"].upper(), transcoded["uri"], sorted((k, str(v)) for k, v in pairs), body


def check_module(pool, module, package, harness, report, limit):
    entries = harness.list()
    numbers = not any(kind == "R" and info == "names" for kind, _, info in entries)
    counts = {"messages": 0, "methods": 0, "from discovery documents": 0, "only hold nested types": 0, "without an HTTP rule": 0, "failed": 0}

    def fail(name, detail):
        counts["failed"] += 1
        if counts["failed"] <= limit:
            report.append("%s %s: %s" % (module, name, detail))

    for kind, name, info in entries:
        full = package + "." + name
        if kind == "M":
            try:
                d = pool.FindMessageTypeByName(full)
            except KeyError:
                counts["from discovery documents"] += 1
                continue
            if info == "0" and len(d.fields) > 0:
                counts["only hold nested types"] += 1
                continue
            counts["messages"] += 1
            cls = message_factory.GetMessageClass(d)
            for variant in range(variants(d) + 1):
                message = cls()
                # The last variant is the zero values.
                zeros = variant == variants(d)
                Filler(pool, 0 if zeros else variant, zeros).fill(message)
                expected_text = json_format.MessageToJson(message, use_integers_for_enums=numbers, descriptor_pool=pool, indent=None)
                answer = harness.ask("M %s %s" % (name, expected_text))
                if answer.startswith("ERR"):
                    fail(name, "%s for %s" % (answer, expected_text[:300]))
                    break
                if not same(json.loads(answer), json.loads(expected_text)):
                    fail(name, "\n  expected %s\n  got      %s" % (expected_text[:600], answer[:600]))
                    break
        else:
            try:
                method = pool.FindMethodByName(full)
            except KeyError:
                counts["from discovery documents"] += 1
                continue
            if not method.GetOptions().HasExtension(annotations_pb2.http):
                counts["without an HTTP rule"] += 1
                continue
            counts["methods"] += 1
            for zeros in (False, True):
                if not check_call(pool, method, name, numbers, harness, fail, zeros):
                    break
    return counts


def check_call(pool, method, name, numbers, harness, fail, zeros):
    """Returns whether the call matched."""
    request = message_factory.GetMessageClass(method.input_type)()
    Filler(pool, 0, zeros).fill(request)
    rule = method.GetOptions().Extensions[annotations_pb2.http]
    set_path_values(request, http_options(rule)[0]["uri"])
    try:
        expected = expected_call(pool, method, request, numbers)
    except (ValueError, TypeError) as e:
        expected = ("invalid", str(e))
    request_text = json_format.MessageToJson(request, use_integers_for_enums=numbers, descriptor_pool=pool, indent=None)
    answer = harness.ask("R %s %s" % (name, request_text))
    if answer.startswith("ERR"):
        fail(name, answer)
        return False
    got = json.loads(answer)
    if expected[0] == "invalid" or "invalid" in got:
        if not (expected[0] == "invalid" and "invalid" in got):
            fail(name, "expected %s, got %s" % (expected, got))
            return False
        return True
    url = urlsplit(got["url"])
    got_query = sorted((k, v) for k, v in parse_qsl(url.query, keep_blank_values=True) if k != "$alt")
    got_body = None if got["body"] is None else json.loads(got["body"])
    want_method, want_path, want_query, want_body = expected
    if "raw" in got:
        # The library sends a google.api.HttpBody as the body itself, with
        # its own content type. Python writes it as JSON, with any other
        # fields of the body, which the library sends in the query.
        got_body, want_body, want_query = raw_body(method, json.loads(got["raw"]), want_body, want_query)
    # Python leaves path variables out of a body that is one field, such
    # as "secret.name" when the body is "secret". Sending them in both
    # places is also accepted.
    drop_path_fields(got_body, http_options(method.GetOptions().Extensions[annotations_pb2.http]), got["url"], want_path)
    problems = []
    if got["method"] != want_method:
        problems.append("method %s, not %s" % (got["method"], want_method))
    if unquote(url.path) != want_path and enum_path(method, request, unquote(url.path)) != want_path:
        problems.append("path %s, not %s" % (unquote(url.path), want_path))
    if not same_query(got_query, want_query):
        problems.append("query\n    got      %s\n    expected %s" % (got_query, want_query))
    if not same(got_body, want_body):
        problems.append("body\n    got      %s\n    expected %s" % (json.dumps(got_body)[:600], json.dumps(want_body)[:600]))
    if problems:
        fail(name, "; ".join(problems))
        return False
    return True


def main():
    repo, descriptor_set = sys.argv[1:3]
    harnesses = {os.path.basename(path): path for path in sys.argv[3:]}
    fds = descriptor_pb2.FileDescriptorSet.FromString(open(descriptor_set, "rb").read())
    pool = descriptor_pool.DescriptorPool()
    for f in fds.file:
        pool.Add(f)
    report = []
    totals = {}
    failed_modules = []
    for module, package in modules(repo):
        if module not in harnesses:
            continue
        harness = Harness(harnesses[module])
        counts = check_module(pool, module, package, harness, report, 5)
        harness.close()
        for k in counts:
            totals[k] = totals.get(k, 0) + counts[k]
        if counts["failed"]:
            failed_modules.append("%s (%d)" % (module, counts["failed"]))
    print("\n".join(report))
    print("checked %d message types and %d methods; %d failed" % (totals.get("messages", 0), totals.get("methods", 0), totals.get("failed", 0)))
    print("not checked: " + ", ".join("%d %s" % (totals.get(k, 0), k) for k in ("from discovery documents", "only hold nested types", "without an HTTP rule")))
    if failed_modules:
        print("failures in: " + ", ".join(failed_modules))
        sys.exit(1)


if __name__ == "__main__":
    main()
