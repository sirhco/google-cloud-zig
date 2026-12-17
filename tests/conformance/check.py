"""Compares this library with Google's reference implementations.

For each message type and method of the generated modules that come from proto
files, fills messages with sample values and checks that
- the library decodes the ProtoJSON that Python's protobuf writes, and encodes
  it again to the same JSON, and
- the library turns a request into the same URL, query and body as
  google.api_core's path_template.transcode, as Google's Python clients do,
  for each of the method's URL mappings.

Each message is filled once for each member of its largest oneof, and once with
zero values in the fields that track whether they are set. Messages are filled
three levels deep, and repeated fields and maps get two values.

Usage: check.py <repo> <descriptor set> <harness>...

Each harness is tests/conformance/harness.zig compiled for one generated
module, and named after it. "zig build conformance -Dregenerate" runs this.
"""

import json
import os
import re
import subprocess
import sys
from decimal import Decimal, InvalidOperation
from urllib.parse import urlsplit, parse_qsl, unquote

from google.api import annotations_pb2
from google.api_core import path_template, rest_helpers
from google.protobuf import descriptor, descriptor_pb2, descriptor_pool, json_format, message_factory

FD = descriptor.FieldDescriptor
MAX_DEPTH = 3
SAMPLE_STRING = 'a "quoted" é ✓\n'


def modules(repo):
    """Yields each generated module and its package."""
    text = open(os.path.join(repo, "src/generated/modules.zon")).read()
    for module, path in re.findall(r'\.module = "([^"]+)",\s*\.path = "([^"]+)"', text):
        yield module, path[: -len(".zig")].replace("/", ".")


def discovery_packages(repo):
    """The packages of the APIs that come from discovery documents, which Python's
    reference implementations do not cover."""
    text = open(os.path.join(repo, "tools/generator/services.zon")).read()
    return set(re.findall(r'\.file = "[^"]+", \.package = "([^"]+)"', text))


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
    """One fill for each member of the largest oneof, and at least one."""
    sizes = [len(o.fields) for o in d.oneofs if not (len(o.fields) == 1 and getattr(o, "is_synthetic", False))]
    return max(sizes, default=1)


class HarnessError(Exception):
    pass


class Harness:
    def __init__(self, path):
        self.path = path
        self.process = subprocess.Popen([path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")

    def ask(self, line):
        self.process.stdin.write(line + "\n")
        self.process.stdin.flush()
        answer = self.process.stdout.readline()
        if not answer.endswith("\n"):
            raise HarnessError("%s stopped without answering" % self.path)
        return answer[:-1]

    def list(self):
        entries = []
        self.process.stdin.write("list\n")
        self.process.stdin.flush()
        while True:
            line = self.process.stdout.readline()
            if not line.endswith("\n"):
                raise HarnessError("%s stopped while listing" % self.path)
            if line == "END\n":
                return entries
            entries.append(line[:-1].split(" ", 2))

    def close(self):
        self.process.stdin.close()
        if self.process.wait() != 0:
            raise HarnessError("%s exited with %d" % (self.path, self.process.returncode))


def no_duplicates(pairs):
    keys = [k for k, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate keys: %s" % keys)
    return dict(pairs)


def parse(text):
    return json.loads(text, object_pairs_hook=no_duplicates)


def same(a, b):
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b
    if isinstance(a, int) and isinstance(b, int):
        return a == b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        return float(a) == float(b)
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(same(a[k], b[k]) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    return a == b


# Types whose JSON is not an object of their fields.
SPECIAL_JSON = {"google.protobuf." + n for n in ["Any", "Duration", "FieldMask", "ListValue", "Struct", "Timestamp", "Value"]} | {
    "google.protobuf.%sValue" % w for w in ["Double", "Float", "Int64", "UInt64", "Int32", "UInt32", "Bool", "String", "Bytes"]
}


def null_values(d, value):
    """With use_integers_for_enums, Python writes google.protobuf.NullValue as 0.
    ProtoJSON, and this library, write null. Turns those fields into null."""
    if not isinstance(value, dict) or d.full_name in SPECIAL_JSON:
        return
    for field in d.fields:
        if field.json_name not in value:
            continue
        v = value[field.json_name]
        if field.enum_type is not None and field.enum_type.full_name == "google.protobuf.NullValue":
            value[field.json_name] = [None] * len(v) if isinstance(v, list) else None
        elif field.message_type is not None and field.message_type.GetOptions().map_entry:
            value_field = field.message_type.fields_by_name["value"]
            for key in v:
                if value_field.enum_type is not None and value_field.enum_type.full_name == "google.protobuf.NullValue":
                    v[key] = None
                elif value_field.message_type is not None:
                    null_values(value_field.message_type, v[key])
        elif field.message_type is not None:
            for item in v if isinstance(v, list) else [v]:
                null_values(field.message_type, item)


def to_json(pool, message, numbers):
    """The JSON of a message, as Google's Python clients write it, but with null
    for NullValue fields."""
    value = json.loads(json_format.MessageToJson(message, use_integers_for_enums=numbers, descriptor_pool=pool, indent=None))
    if numbers:
        null_values(message.DESCRIPTOR, value)
    return value


def same_query(got, want):
    """Compares query parameters, reading numbers exactly: Python writes a zero
    float as "0.0", this library as "0"."""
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
        return Decimal(text)
    except InvalidOperation:
        return text


def http_options(rule):
    options = []
    for r in [rule] + list(rule.additional_bindings):
        verb = r.WhichOneof("pattern")
        if verb == "custom":
            option = {"method": r.custom.kind.lower(), "uri": r.custom.path}
        else:
            option = {"method": verb, "uri": getattr(r, verb)}
        if r.body:
            option["body"] = r.body
        options.append(option)
    return options


PATH_VARIABLE = re.compile(r"\{([^}=]+)(?:=([^}]*))?\}")


def field_at(message, field_path):
    """The message that holds the last field of "field_path", and that field."""
    target = message
    parts = field_path.split(".")
    for part in parts[:-1]:
        target = getattr(target, part)
    return target, target.DESCRIPTOR.fields_by_name[parts[-1]]


def set_path_values(request, uri):
    """Sets each path variable of "uri" to a value that its pattern matches."""
    for field_path, pattern in PATH_VARIABLE.findall(uri):
        pattern = pattern or "*"
        value = "/".join("x1/y2" if s == "**" else ("v1" if s == "*" else s) for s in pattern.split("/"))
        target, field = field_at(request, field_path)
        if field.type == FD.TYPE_STRING:
            setattr(target, field.name, value)
        elif field.type == FD.TYPE_ENUM:
            # The zero value means "not set", which a path cannot leave out.
            setattr(target, field.name, field.enum_type.values[-1].number)


def drop_path_fields(body, option, request):
    """Python leaves path variables out of a body that is one field, such as
    "secret.name" when the body is "secret". Sending them in both places is also
    accepted, so this drops them from the library's body, if they hold the value
    in the path."""
    if not isinstance(body, dict) or option.get("body") in (None, "*"):
        return
    prefix = option["body"] + "."
    for field_path, _ in PATH_VARIABLE.findall(option["uri"]):
        if not field_path.startswith(prefix):
            continue
        target_message, field = field_at(request, field_path)
        parts = [json_name(p) for p in field_path[len(prefix):].split(".")]
        target = body
        for part in parts[:-1]:
            target = target.get(part) if isinstance(target, dict) else None
        if isinstance(target, dict) and target.get(parts[-1]) == getattr(target_message, field.name):
            del target[parts[-1]]


def raw_body(method, raw, want_body, want_query):
    """The library sends a google.api.HttpBody as the body itself, with its own
    content type. Python writes it as JSON, with any other fields of the body,
    which the library sends in the query."""
    want = want_body
    if isinstance(want_body, dict) and "contentType" not in want_body:
        for field in method.input_type.fields:
            if field.message_type is not None and field.message_type.full_name == "google.api.HttpBody":
                want = want_body.pop(field.json_name, None)
                for key, value in rest_helpers.flatten_query_params(want_body, strict=True):
                    want_query = sorted(want_query + [(key, str(value))])
                break
    return raw, want, want_query


def enum_path(option, request, path):
    """Python sends an enum in a path by number, this library by name. Both are
    accepted. Returns "path" with the names of enum path variables as numbers."""
    segments = path.split("/")
    template = option["uri"].split("/")
    if len(segments) != len(template):
        return path
    for i, part in enumerate(template):
        whole = PATH_VARIABLE.fullmatch(part)
        if whole is None:
            continue
        _, field = field_at(request, whole.group(1))
        if field.enum_type is not None and field.enum_type.values_by_name.get(segments[i]) is not None:
            segments[i] = str(field.enum_type.values_by_name[segments[i]].number)
    return "/".join(segments)


def first_match(options, request):
    """The URL mapping that Google's Python clients use for "request"."""
    for o in options:
        try:
            path_template.transcode([o], request)
            return o
        except ValueError:
            continue
    return None


def json_name(snake):
    head, *rest = snake.split("_")
    return head + "".join(p[:1].upper() + p[1:] for p in rest)


def expected_call(pool, method, options, request, numbers):
    """What Google's Python clients send for "request". Like this library, they
    use the first URL mapping that matches."""
    transcoded = path_template.transcode(options, request)
    body = to_json(pool, transcoded["body"], numbers) if "body" in transcoded else None
    query = to_json(pool, transcoded["query_params"], numbers)
    pairs = rest_helpers.flatten_query_params(query, strict=True)
    return transcoded["method"].upper(), transcoded["uri"], sorted((k, str(v)) for k, v in pairs), body


def check_module(pool, module, package, is_discovery, harness, report, limit):
    entries = harness.list()
    numbers = not any(kind == "R" and info == "names" for kind, _, info in entries)
    counts = {"messages": 0, "methods": 0, "bindings": 0, "shadowed": 0, "from discovery documents": 0, "only hold nested types": 0, "failed": 0}

    def fail(name, detail):
        counts["failed"] += 1
        if counts["failed"] <= limit:
            report.append("%s %s: %s" % (module, name, detail))

    for kind, name, info in entries:
        full = package + "." + name
        if is_discovery:
            counts["from discovery documents"] += 1
            continue
        if kind == "M":
            try:
                d = pool.FindMessageTypeByName(full)
            except KeyError:
                fail(name, "no such message in the descriptor set")
                continue
            if info == "0" and len(d.fields) > 0:
                # The generator writes such a message without fields.
                counts["only hold nested types"] += 1
                continue
            counts["messages"] += 1
            check_message(pool, d, name, numbers, harness, fail)
        else:
            try:
                method = pool.FindMethodByName(full)
            except KeyError:
                fail(name, "no such method in the descriptor set")
                continue
            if not method.GetOptions().HasExtension(annotations_pb2.http):
                fail(name, "the method has no HTTP rule")
                continue
            counts["methods"] += 1
            options = http_options(method.GetOptions().Extensions[annotations_pb2.http])
            for index in range(len(options)):
                counts["bindings"] += 1
                results = [check_call(pool, method, options, index, name, numbers, harness, fail, zeros) for zeros in (False, True)]
                if "shadowed" in results:
                    counts["shadowed"] += 1
                if False in results:
                    break
    return counts


def check_message(pool, d, name, numbers, harness, fail):
    cls = message_factory.GetMessageClass(d)
    count = variants(d)
    # The last fill holds zero values.
    for variant in range(count + 1):
        zeros = variant == count
        message = cls()
        Filler(pool, 0 if zeros else variant, zeros).fill(message)
        text = json_format.MessageToJson(message, use_integers_for_enums=numbers, descriptor_pool=pool, indent=None)
        expected = to_json(pool, message, numbers)
        answer = harness.ask("M %s %s" % (name, text))
        if answer.startswith("ERR"):
            fail(name, "%s for %s" % (answer, text[:300]))
            return
        if not same(parse(answer), expected):
            fail(name, "\n  expected %s\n  got      %s" % (json.dumps(expected)[:600], answer[:600]))
            return


def check_call(pool, method, options, index, name, numbers, harness, fail, zeros):
    """Checks a request filled for URL mapping "index". Returns whether it
    matched."""
    option = options[index]
    request = message_factory.GetMessageClass(method.input_type)()
    Filler(pool, 0, zeros).fill(request)
    # So that the earlier mappings do not match, clears their path variables,
    # unless this mapping has them too.
    own = {field_path for field_path, _ in PATH_VARIABLE.findall(option["uri"])}
    for earlier in options[:index]:
        for field_path, _ in PATH_VARIABLE.findall(earlier["uri"]):
            if field_path not in own:
                target, field = field_at(request, field_path)
                target.ClearField(field.name)
    set_path_values(request, option["uri"])
    try:
        expected = expected_call(pool, method, options, request, numbers)
    except (ValueError, TypeError) as e:
        expected = ("invalid", str(e))
    request_text = json_format.MessageToJson(request, use_integers_for_enums=numbers, descriptor_pool=pool, indent=None)
    answer = harness.ask("R %s %s" % (name, request_text))
    label = "%s (%s %s%s)" % (name, option["method"].upper(), option["uri"], ", zero values" if zeros else "")
    if answer.startswith("ERR"):
        fail(label, answer)
        return False
    got = parse(answer)
    if expected[0] == "invalid" or "invalid" in got:
        if not (expected[0] == "invalid" and "invalid" in got):
            fail(label, "expected %s, got %s" % (expected, got))
            return False
        return True
    url = urlsplit(got["url"])
    got_query = sorted((k, v) for k, v in parse_qsl(url.query, keep_blank_values=True) if k != "$alt")
    got_body = None if got["body"] is None else parse(got["body"])
    want_method, want_path, want_query, want_body = expected
    if "raw" in got:
        if got_body is not None:
            fail(label, "both a raw body and a JSON body")
            return False
        got_body, want_body, want_query = raw_body(method, parse(got["raw"]), want_body, want_query)
    used = first_match(options, request) or option
    drop_path_fields(got_body, used, request)
    problems = []
    if got["method"] != want_method:
        problems.append("method %s, not %s" % (got["method"], want_method))
    path = unquote(url.path)
    if path != want_path and enum_path(used, request, path) != want_path:
        problems.append("path %s, not %s" % (path, want_path))
    if not same_query(got_query, want_query):
        problems.append("query\n    got      %s\n    expected %s" % (got_query, want_query))
    if not same(got_body, want_body):
        problems.append("body\n    got      %s\n    expected %s" % (json.dumps(got_body)[:600], json.dumps(want_body)[:600]))
    if problems:
        fail(label, "; ".join(problems))
        return False
    # An earlier mapping whose path variables are all among this one's takes
    # every request, in Google's clients as here.
    return True if used is option else "shadowed"


def main():
    repo, descriptor_set = sys.argv[1:3]
    harnesses = {os.path.basename(path): path for path in sys.argv[3:]}
    fds = descriptor_pb2.FileDescriptorSet.FromString(open(descriptor_set, "rb").read())
    pool = descriptor_pool.DescriptorPool()
    for f in fds.file:
        pool.Add(f)
    discoveries = discovery_packages(repo)
    all_modules = list(modules(repo))
    missing = {m for m, _ in all_modules} ^ set(harnesses)
    if missing:
        sys.exit("modules and harnesses differ: " + ", ".join(sorted(missing)))

    report = []
    totals = {}
    failed_modules = []
    for module, package in all_modules:
        harness = Harness(harnesses[module])
        counts = check_module(pool, module, package, package in discoveries, harness, report, 5)
        harness.close()
        for k in counts:
            totals[k] = totals.get(k, 0) + counts[k]
        if counts["failed"]:
            failed_modules.append("%s (%d)" % (module, counts["failed"]))
    print("\n".join(report))
    print("checked %d message types, and %d methods with %d URL mappings; %d failed" % (totals["messages"], totals["methods"], totals["bindings"], totals["failed"]))
    print("%d URL mappings are never used, because an earlier one of the method takes every request" % totals["shadowed"])
    print("not checked: %d types and methods from discovery documents, %d messages that only hold nested types" % (totals["from discovery documents"], totals["only hold nested types"]))
    if failed_modules:
        print("failures in: " + ", ".join(failed_modules))
        sys.exit(1)
    if totals["messages"] == 0 or totals["methods"] == 0:
        sys.exit("nothing was checked")


if __name__ == "__main__":
    main()
