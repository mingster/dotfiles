"""Shared code of check-android-ui-standards.sh and check-ios-ui-standards.sh.

Standard library only, Python 3.9 or newer. Every "cannot verify" case raises
CannotVerify, which run() turns into exit 2.
"""
import json
import os
import re
import sys
import traceback
import xml.etree.ElementTree as ET
from collections import defaultdict

ANDROID_NS = "{http://schemas.android.com/apk/res/android}"


class CannotVerify(Exception):
    pass


def run(tool, main):
    """Run a checker. A crash is "cannot verify" (2), never "rule broken" (1)."""
    try:
        sys.exit(main())
    except CannotVerify as exc:
        print(f"{tool}: {exc}", file=sys.stderr)
        sys.exit(2)
    except Exception:
        traceback.print_exc()
        print(f"{tool}: internal error, cannot verify", file=sys.stderr)
        sys.exit(2)


# --- files -------------------------------------------------------------------

def walk(root, skip_dirs, ignore_paths):
    """Yield (full path, relative path, name). Skipped and ignored folders are never opened."""

    def on_error(exc):
        raise CannotVerify(f"cannot traverse directory {exc.filename}: {exc.strerror}")

    def ignored(rel):
        return any(pat and pat in rel for pat in ignore_paths)

    def relative(full):
        return os.path.relpath(full, root).replace(os.sep, "/")

    for dirpath, dirnames, filenames in os.walk(root, onerror=on_error):
        kept = []
        for name in sorted(dirnames):
            full = os.path.join(dirpath, name)
            if name in skip_dirs or ignored(relative(full) + "/"):
                continue
            if os.path.islink(full):
                print(f"note: symlinked folder not followed: {relative(full)}", file=sys.stderr)
                continue
            kept.append(name)
        dirnames[:] = kept
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = relative(full)
            if not ignored(rel):
                yield full, rel, name


def read_bytes(full, rel):
    try:
        with open(full, "rb") as handle:
            return handle.read()
    except OSError as exc:
        raise CannotVerify(f"cannot read {rel}: {exc.strerror}")


def decode(data, rel, encoding="utf-8-sig"):
    try:
        return data.decode(encoding)
    except (UnicodeError, LookupError) as exc:
        raise CannotVerify(f"cannot decode {rel}: {exc}")


def read_source(full, rel):
    """Strict UTF-8, with or without a BOM."""
    return decode(read_bytes(full, rel), rel)


def read_marked_text(full, rel):
    """Text that may be UTF-16 (by BOM) or declare an XML encoding, else strict UTF-8."""
    data = read_bytes(full, rel)
    if data.startswith((b"\xff\xfe", b"\xfe\xff")):
        return decode(data, rel, "utf-16")
    declared = re.match(rb"<\?xml[^>]*?encoding\s*=\s*[\"']([A-Za-z0-9._-]+)[\"']", data)
    if declared:
        return decode(data, rel, declared.group(1).decode("ascii"))
    return decode(data, rel)


def parse_xml(full, rel):
    try:
        return ET.fromstring(read_bytes(full, rel))
    except (ET.ParseError, LookupError, ValueError) as exc:
        raise CannotVerify(f"malformed XML {rel}: {exc}")


# --- config ------------------------------------------------------------------

def load_config(path, defaults):
    """Return a copy of defaults updated from the JSON file. Every value is a list of strings."""
    config = dict(defaults)
    if not path:
        return config
    try:
        user = json.loads(read_source(path, path))
    except ValueError as exc:
        raise CannotVerify(f"invalid config {path}: {exc}")
    if not isinstance(user, dict):
        raise CannotVerify(f"invalid config {path}: must be a JSON object")
    for key, value in user.items():
        if key not in defaults:
            raise CannotVerify(f"invalid config {path}: unknown key '{key}'")
        if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
            raise CannotVerify(f"invalid config {path}: '{key}' must be a list of strings")
        config[key] = value
    for pattern in config.get("banned_url_patterns", []):
        try:
            re.compile(pattern)
        except re.error as exc:
            raise CannotVerify(f"invalid config {path}: bad regex '{pattern}': {exc}")
    return config


def matches_any(text, patterns):
    return any(pattern and pattern in text for pattern in patterns)


def banned_hits(text, patterns):
    """(line number, pattern) for every raw line that matches. Comments count on purpose."""
    compiled = [(p, re.compile(p)) for p in patterns if p]
    for number, line in enumerate(text.splitlines(), 1):
        for raw, regex in compiled:
            if regex.search(line):
                yield number, raw


# --- source scanner ----------------------------------------------------------

_CODE_TOKENS = {
    "kotlin": r'//|/\*|"""|"|\'|`',
    # Groovy reads every token, because the one before a "/" decides what the "/" means.
    "groovy": r'//|/\*|"""|\'\'\'|"|\'|\$/|/|\w+|[\r\n]|[^ \t]',
    "swift": r'//|/\*|#*"""|#*"',
}
# Reserved and contextual words of apache/groovy GroovyLexer.g4, and its literal words.
_GROOVY_KEYWORDS = frozenset(
    """abstract as assert async await boolean break byte case catch char class const continue
    def default defer do double else enum extends false final finally float for goto if
    implements import in instanceof int interface long module native new non null package
    permits private protected public record return sealed short static strictfp super switch
    synchronized this threadsafe throw throws trait transient true try val var void volatile
    while yield""".split()
)
# Inside a string interpolation the scanner also counts the brackets that end it.
_BRACKETS = {"kotlin": "{}", "groovy": "{}", "swift": "()"}


def _is_groovy_value_word(token):
    """A number, or a name that is not a keyword."""
    return (token[0].isalnum() or token[0] == "_") and token not in _GROOVY_KEYWORDS


class _Scanner:
    def __init__(self, source, language, rel):
        self.source = source
        self.language = language
        self.rel = rel
        self.comments = []
        self.contents = []
        tokens = _CODE_TOKENS[language]
        opener, closer = _BRACKETS[language]
        self.top = re.compile(tokens)
        # A lone carriage return ends a line in Groovy.
        self.line_end = re.compile(r"[\r\n]" if language == "groovy" else r"\n")
        self.nested = re.compile(f"{re.escape(opener)}|{re.escape(closer)}|{tokens}")

    def fail(self, what, position):
        line = self.source.count("\n", 0, position) + 1
        raise CannotVerify(f"{what} at {self.rel}:{line}")

    def code(self, position, interpolation_start=None):
        """Scan code. Inside an interpolation, return the index after its closing bracket."""
        inside = interpolation_start is not None
        regex = self.nested if inside else self.top
        opener, closer = _BRACKETS[self.language]
        depth = 0
        # Groovy only: is the last code token one that a "/" can divide?
        divides = False
        while True:
            match = regex.search(self.source, position)
            if not match:
                if inside:
                    self.fail("unterminated string interpolation", interpolation_start)
                return len(self.source)
            token, start, position = match.group(), match.start(), match.end()
            if token == "//":
                newline = self.line_end.search(self.source, position)
                position = newline.start() if newline else len(self.source)
                self.comments.append((start, position))
            elif token == "/*":
                position = self.block_comment(start)
                self.comments.append((start, position))
                if self.line_end.search(self.source, start, position):
                    divides = False
            elif token == "`":
                end = self.source.find("`", position)
                if end < 0 or "\n" in self.source[position:end]:
                    self.fail("unterminated backtick name", start)
                self.contents.append((position, end))
                position = end + 1
            elif token == "$/":
                self.fail("unsupported Groovy dollar slashy string", start)
            elif token == "/" and self.language == "groovy":
                if not divides:
                    self.fail("unsupported Groovy slashy string", start)
                divides = False
            elif inside and token == opener:
                depth += 1
                divides = False
            elif inside and token == closer:
                if depth == 0:
                    return position
                depth -= 1
                divides = False
            elif token.lstrip("#")[:1] in ('"', "'"):
                position = self.string(token, start)
                divides = False
            else:
                divides = token in (")", "]") or _is_groovy_value_word(token)

    def block_comment(self, start):
        # Kotlin and Swift nest /* */ comments, unlike Java and Groovy. See "Comments" in
        # the Kotlin language specification and "Lexical Structure" in the Swift book.
        if self.language == "groovy":
            end = self.source.find("*/", start + 2)
            if end < 0:
                self.fail("unterminated comment", start)
            return end + 2
        depth = 0
        for match in re.compile(r"/\*|\*/").finditer(self.source, start):
            depth += 1 if match.group() == "/*" else -1
            if depth == 0:
                return match.end()
        self.fail("unterminated comment", start)

    def string(self, token, start):
        """Blank the contents of the string opened by token. Return the index after it."""
        hashes = token[: len(token) - len(token.lstrip("#"))]
        quote = token[len(hashes):]
        triple = len(quote) == 3
        escape = "\\" + hashes
        interpolation = None
        if self.language == "swift":
            interpolation = escape + "("
        elif quote[0] == '"':
            interpolation = "${"
        if self.language == "kotlin" and triple:
            escape = None
        parts = [f"(?P<close>{re.escape(quote + hashes)})"]
        if interpolation:
            parts.append(f"(?P<interpolation>{re.escape(interpolation)})")
        if escape:
            parts.append(f"(?P<escape>{re.escape(escape)})")
        if not triple:
            parts.append(r"(?P<newline>\n)")
        regex = re.compile("|".join(parts))
        position = segment = start + len(token)
        while True:
            match = regex.search(self.source, position)
            if not match or match.lastgroup == "newline":
                self.fail("unterminated string", start)
            position = match.end()
            if match.lastgroup == "escape":
                if not triple and self.source[position: position + 1] == "\n":
                    self.fail("unterminated string", start)
                position += 1
            elif match.lastgroup == "interpolation":
                self.contents.append((segment, match.start()))
                position = segment = self.code(position, start)
            else:
                end = match.start()
                # A raw string may end with extra quotes, which belong to its contents.
                while triple and self.language != "swift" and self.source[position: position + 1] == quote[0]:
                    position += 1
                    end += 1
                self.contents.append((segment, end))
                return position


def _blank(source, ranges):
    pieces = []
    done = 0
    for start, end in sorted(ranges):
        pieces.append(source[done:start])
        pieces.append(re.sub(r"[^\r\n]", " ", source[start:end]))
        done = end
    pieces.append(source[done:])
    return "".join(pieces)


_DELIMITER = re.compile(r"[()\[\]{}]")
_OPENER_OF = {")": "(", "]": "[", "}": "{"}


def _check_delimiters(code, rel):
    """Every ( [ { in code closes in order. code has comments and string contents blanked."""
    opened = []
    for match in _DELIMITER.finditer(code):
        found = match.group()
        if found not in _OPENER_OF:
            opened.append(match)
        elif not opened or opened.pop().group() != _OPENER_OF[found]:
            raise CannotVerify(f"unmatched '{found}' at {rel}:{line_of(code, match.start())}")
    if opened:
        last = opened[-1]
        raise CannotVerify(f"unclosed '{last.group()}' at {rel}:{line_of(code, last.start())}")


def views(source, language, rel="<source>"):
    """Return (code, text), both as long as source with the same newlines.

    code has comments and string contents blanked. text has only comments blanked.
    language is "kotlin", "groovy" or "swift". Kotlin and Swift with unbalanced
    delimiters raise CannotVerify.
    """
    scanner = _Scanner(source, language, rel)
    try:
        scanner.code(0)
    except RecursionError:
        raise CannotVerify(f"string interpolation nested too deep in {rel}")
    code = _blank(source, scanner.comments + scanner.contents)
    if language != "groovy":
        _check_delimiters(code, rel)
    return code, _blank(source, scanner.comments)


def line_of(source, position):
    return source.count("\n", 0, position) + 1


def matches_by_line(regex, code):
    """{line number: first match that starts on it} over the whole file."""
    found = {}
    line, counted = 1, 0
    for match in regex.finditer(code):
        line += code.count("\n", counted, match.start())
        counted = match.start()
        found.setdefault(line, match)
    return found


def all_matches_by_line(regex, code):
    """{line number: [matches that start on it]} over the whole file."""
    found = defaultdict(list)
    line, counted = 1, 0
    for match in regex.finditer(code):
        line += code.count("\n", counted, match.start())
        counted = match.start()
        found[line].append(match)
    return found


def balanced_call(code, start, rel):
    """The text from start through the parenthesis that closes the first one after it."""
    depth = 0
    for match in re.compile(r"[()]").finditer(code, start):
        depth += 1 if match.group() == "(" else -1
        if depth == 0:
            return code[start: match.end()]
    raise CannotVerify(f"unbalanced parentheses at {rel}:{line_of(code, start)}")


# --- previews ----------------------------------------------------------------

# Preview code is not checked. When its extent is unclear, skip less, never more.
_KOTLIN_PREVIEW = re.compile(r"(?m)^[ \t]*@Preview\b")
_SWIFT_PREVIEW = re.compile(
    r"(?m)^[ \t]*#Preview\b|^[^{\n]*\b(?:struct|class|enum|extension)\b[^{\n]*\bPreviewProvider\b"
)
_ANNOTATION = re.compile(r"\s*@[\w.:]+")
_FUNCTION = re.compile(r"\s*(?:(?:private|internal|public|protected|override|inline|suspend|actual)\s+)*fun\b")
# The only shapes a preview may have: a name on the same line as "fun", then after the
# parameters an optional simple return type and the body opener on that same line.
_PARAMETERS = re.compile(r"[^(){}=;\r\n]*\(")
_BODY = re.compile(r"[ \t]*(?::[ \t]*[\w.]+(?:<[\w.<>,?* \t]*>)?\??[ \t]*)?(?P<opener>[{=])")


def _closing(code, position):
    """The index after the bracket that closes the one at position, or None."""
    depth = 0
    for match in re.compile(r"[(){}\[\]]").finditer(code, position):
        depth += 1 if match.group() in "({[" else -1
        if depth == 0:
            return match.end()
    return None


def _find_outside_brackets(code, position, wanted):
    """The first character of wanted after position that is not inside ( ) or [ ]."""
    depth = 0
    for match in re.compile(rf"[()\[\]{re.escape(wanted)}]").finditer(code, position):
        if match.group() in "([":
            depth += 1
        elif match.group() in ")]":
            depth -= 1
        elif depth == 0:
            return match.start()
    return None


def _expression_end(code, position):
    """The end of the expression body that starts at position: the first line end outside brackets.

    None when a bracket in it never closes.
    """
    while position < len(code) and code[position].isspace():
        position += 1
    for match in re.compile(r"[({\[\n]").finditer(code, position):
        if match.start() < position:
            continue
        if match.group() == "\n":
            if not code[match.end():].lstrip().startswith((".", "?.", "?:")):
                return match.start()
        else:
            position = _closing(code, match.start())
            if position is None:
                return None
    return len(code)


def _kotlin_preview_end(code, position):
    """Where the function annotated at position ends, or None when it is not a function."""
    while True:
        rest = position
        while rest < len(code) and code[rest].isspace():
            rest += 1
        if code[rest: rest + 1] == "(":
            position = _closing(code, rest)
            if position is None:
                return None
            continue
        annotation = _ANNOTATION.match(code, position)
        if not annotation:
            break
        position = annotation.end()
    function = _FUNCTION.match(code, position)
    if not function:
        return None
    parameters = _PARAMETERS.match(code, function.end())
    after = _closing(code, parameters.end() - 1) if parameters else None
    body = _BODY.match(code, after) if after is not None else None
    if not body:
        return None
    if body.group("opener") == "{":
        return _closing(code, body.start("opener"))
    return _expression_end(code, body.end())


def preview_lines(code, language):
    """Line numbers of @Preview functions (kotlin) or #Preview and PreviewProvider blocks (swift)."""
    skipped = set()
    for match in (_KOTLIN_PREVIEW if language == "kotlin" else _SWIFT_PREVIEW).finditer(code):
        if language == "kotlin":
            end = _kotlin_preview_end(code, match.end())
        else:
            body = _find_outside_brackets(code, match.end(), "{")
            end = _closing(code, body) if body is not None else None
        if end is not None:
            skipped.update(range(line_of(code, match.start()), line_of(code, end - 1) + 1))
    return skipped


# --- Gradle ------------------------------------------------------------------

_GRADLE_TOKEN = re.compile(r"(?P<name>[^\W\d]\w*(?:\s*\.\s*[^\W\d]\w*)*)|(?P<brace>[{}])")
_CONTROL_BLOCKS = frozenset({"else", "try", "finally", "do"})
_ASSIGN = re.compile(r"\s*\+?=(?!=)")
_FALSE = {
    "kotlin": re.compile(r"[ \t\r]*=(?!=)\s*false\b"),
    "groovy": re.compile(r"(?:[ \t\r]*=(?!=)\s*|[ \t]+)false\b"),
}
_STATEMENT_END = re.compile(r"[ \t\r]*(?=\n|;|\}|$)")
# =, += and the other compound assignments, but not == or !=.
_WRITE_ASSIGN = re.compile(r"\s*(?:[-+*/%&|^]|<<|>>>?)?=(?!=)")
# A call. Groovy also calls without parentheses: "name value".
_CALL = {
    "kotlin": re.compile(r"[ \t\r]*[({]"),
    "groovy": re.compile(r"[ \t\r]*[({]|[ \t]+(?!(?:as|in|instanceof)\b)(?=[\w\"'$\[]|!(?!=))"),
}
_FLAG_NAMES = ("useLegacyPackaging", "setUseLegacyPackaging")
_SETTERS = frozenset({"set", "convention", "value"})
# ?.set and !!.set, which the name token does not include.
_SAFE_MEMBER = re.compile(r"\s*(?:\?|!!)\s*\.\s*([^\W\d]\w*)")


def _starts_statement(code, position):
    before = position - 1
    while before >= 0 and code[before] in " \t\r":
        before -= 1
    return before < 0 or code[before] in "\n{};"


def _is_single_false(code, position, language):
    value = _FALSE[language].match(code, position)
    if not value or not _STATEMENT_END.match(code, value.end()):
        return False
    # An operator on the next line continues the expression.
    return not code[value.end():].lstrip().startswith(("|", "&", ".", "?", "^", "==", "!="))


def _is_write(code, position, members, language):
    """The name that ends at position changes the setting. Every other use is a read.

    members are the names dotted after the setting.
    """
    safe = _SAFE_MEMBER.match(code, position)
    if safe:
        members, position = members + [safe.group(1)], safe.end()
    if _WRITE_ASSIGN.match(code, position):
        # "setting.let { other = it }" assigns something else.
        return not members
    if members and members[-1] not in _SETTERS:
        return False
    return bool(_CALL[language].match(code, position))


def _is_override(code, position, chain, language):
    """chain, ending at position, writes anything but false to the jniLibs flag.

    jniLibs may sit anywhere before the flag, so a wrapper such as also { } or
    afterEvaluate { } cannot hide the write.
    """
    flag = next((i for i in reversed(range(len(chain))) if chain[i] in _FLAG_NAMES), None)
    if flag is None or "jniLibs" not in chain[:flag]:
        return False
    members = chain[flag + 1:]
    if not _is_write(code, position, members, language):
        return False
    plain = not members and chain[flag] == "useLegacyPackaging"
    return not (plain and _is_single_false(code, position, language))


def gradle_16kb(code, language, rel):
    """Read android > packaging > jniLibs > useLegacyPackaging from the code view.

    Return (is_subject, problem line or None). is_subject means the file configures
    android or overrides the flag. A subject complies when it sets the exact path at
    least once and never writes anything but false to the flag.
    """
    stack = []
    last_name = None
    subject = False
    settings = []

    def path():
        return [part for block in stack for part in block]

    for match in _GRADLE_TOKEN.finditer(code):
        brace = match.group("brace")
        if brace == "{":
            head = ["?"]
            if (last_name and not code[last_name.end(): match.start()].strip()
                    and _starts_statement(code, last_name.start())
                    and last_name.group() not in _CONTROL_BLOCKS):
                head = re.split(r"\s*\.\s*", last_name.group())
            stack.append(head)
            unwrapped = [part for part in path() if part != "?"]
            subject = subject or (bool(unwrapped) and unwrapped[0] == "android")
        elif brace == "}":
            if not stack:
                raise CannotVerify(f"unbalanced braces at {rel}:{line_of(code, match.start())}")
            stack.pop()
        else:
            last_name = match
            if code[match.end():].lstrip()[:1] == "{":
                continue
            starts = _starts_statement(code, match.start())
            full = path() + re.split(r"\s*\.\s*", match.group())
            unwrapped = [part for part in full if part != "?"]
            is_target = (
                len(unwrapped) >= 4
                and unwrapped[0] == "android"
                and unwrapped[1] in ("packaging", "packagingOptions")
                and unwrapped[2] == "jniLibs"
                and unwrapped[3] in _FLAG_NAMES
            )
            if not is_target and _is_override(code, match.end(), unwrapped, language):
                subject = True
                settings.append((False, line_of(code, match.start())))
                continue
            if not unwrapped or unwrapped[0] != "android":
                continue
            if not is_target and not starts and not _ASSIGN.match(code, match.end()):
                continue
            subject = True
            if is_target and _is_write(code, match.end(), unwrapped[4:], language):
                exact = full == unwrapped and full[3:] == ["useLegacyPackaging"]
                good = exact and starts and _is_single_false(code, match.end(), language)
                settings.append((good, line_of(code, match.start())))
    if stack:
        raise CannotVerify(f"unbalanced braces in {rel}: {len(stack)} block(s) never closed")
    if not subject:
        return False, None
    if not settings:
        return True, 1
    return True, next((line for good, line in settings if not good), None)


# --- Android resources -------------------------------------------------------

def has_monochrome_layer(icon):
    """icon is a parsed <adaptive-icon>. The layer is a direct child with a drawable."""
    return any(
        layer.get(ANDROID_NS + "drawable") or len(layer)
        for layer in icon.findall("monochrome")
    )


def is_locale_folder(name):
    """values-<qualifiers> whose first qualifier after mcc and mnc is a language."""
    if not name.startswith("values-"):
        return False
    qualifiers = name[len("values-"):].split("-")
    while qualifiers and re.fullmatch(r"(?:mcc|mnc)\d+", qualifiers[0]):
        qualifiers.pop(0)
    if not qualifiers:
        return False
    first = qualifiers[0]
    # "car" is the one UI mode qualifier that looks like a language code.
    return first.startswith("b+") or (first != "car" and bool(re.fullmatch(r"[a-z]{2,3}", first)))


def resource_keys(resources):
    return {
        (child.tag, child.get("name"))
        for child in resources
        if child.tag in ("string", "plurals", "string-array")
        and child.get("name")
        and "false" not in (child.get("translatable"), child.get(ANDROID_NS + "translatable"))
    }


# --- Apple resources ---------------------------------------------------------

_QUOTED = r'"(?:[^"\\]|\\.)*"'
_STRINGS_PIECE = re.compile(
    rf"(?P<skip>\s+|/\*.*?\*/|//[^\n]*)|(?P<key>{_QUOTED})"
    rf"(?:\s|/\*.*?\*/|//[^\n]*\n)*=(?:\s|/\*.*?\*/|//[^\n]*\n)*{_QUOTED}"
    r"(?:\s|/\*.*?\*/|//[^\n]*\n)*;",
    re.S,
)


def strings_file_keys(text, rel):
    """Keys of a Localizable.strings file: comments and "key" = "value"; statements only."""
    keys = set()
    position = 0
    while position < len(text):
        match = _STRINGS_PIECE.match(text, position)
        if not match:
            raise CannotVerify(f"cannot parse {rel}:{line_of(text, position)}")
        if match.group("key"):
            keys.add(match.group("key")[1:-1])
        position = match.end()
    return keys


# --- results and baseline ----------------------------------------------------

def load_baseline(path):
    try:
        data = json.loads(read_source(path, path))
    except ValueError as exc:
        raise CannotVerify(f"invalid baseline {path}: {exc}")
    if isinstance(data, dict) and isinstance(data.get("counts"), dict):
        data = data["counts"]
    if not isinstance(data, dict):
        raise CannotVerify(f"invalid baseline {path}: must be a JSON object")
    for rule, count in data.items():
        if type(count) is not int or count < 0:
            raise CannotVerify(f"invalid baseline {path}: '{rule}' must be a whole number, 0 or more")
    return data


def write_baseline_file(path, counts):
    temporary = f"{path}.tmp.{os.getpid()}"
    try:
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        with open(temporary, "w", encoding="utf-8") as handle:
            json.dump(counts, handle, indent=2, sort_keys=True)
            handle.write("\n")
        os.replace(temporary, path)
    except OSError as exc:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise CannotVerify(f"cannot write baseline {path}: {exc.strerror}")


def report(label, profile, violations, baseline_path, write_baseline):
    """Print the findings of a finished scan and return the exit code.

    violations is a list of (rule, relative path, line, message).
    """
    counts = defaultdict(int)
    for rule, _, _, _ in violations:
        counts[rule] += 1

    if write_baseline:
        write_baseline_file(baseline_path, dict(counts))
        print(f"Wrote baseline to {baseline_path} ({len(violations)} total findings)")
        return 0

    allowed = load_baseline(baseline_path) if baseline_path else None
    for rule, rel, line, message in violations:
        print(f"{rel}:{line}: [{rule}] {message}")

    if allowed is None:
        if violations:
            print(f"FAIL {label}: {len(violations)} violation(s) found", file=sys.stderr)
            return 1
        print(f"PASS {label} (profile={profile}, 0 violations)")
        return 0

    failed = False
    for rule in sorted(set(counts) | set(allowed)):
        actual, limit = counts.get(rule, 0), allowed.get(rule, 0)
        if actual > limit:
            print(f"FAIL regression: {rule} actual={actual} > baseline={limit}", file=sys.stderr)
            failed = True
        elif actual < limit:
            print(
                f"FAIL stale baseline: {rule} actual={actual} < baseline={limit} "
                "(rerun with --write-baseline to ratchet down)",
                file=sys.stderr,
            )
            failed = True
    if failed:
        return 1
    print(f"PASS {label} (profile={profile}, findings={len(violations)}, matches baseline)")
    return 0
