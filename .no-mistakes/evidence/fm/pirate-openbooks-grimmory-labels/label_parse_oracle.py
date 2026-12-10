import sys, yaml, json

# godoxy consumes the Docker label value (the substring after the first '=' of
# the label string) and parses it as inline YAML. We model exactly that:
# given the compose-file scalar for the openbooks forward_auth label, decode
# it the way YAML does, split on the first '=', and parse the RHS as YAML.

def parse_value_from_compose_line(line):
    # The line in compose.yaml is a YAML list item: '    - "..."'
    # Strip leading "- " and parse the quoted scalar as YAML to get the
    # decoded label string (this handles the double-quoted \n -> newline).
    scalar_src = line.strip()
    assert scalar_src.startswith("- "), scalar_src
    scalar_src = scalar_src[2:]
    label_string = yaml.safe_load(scalar_src)   # decodes the "..." scalar
    # docker/godoxy label: key=value -> value is the YAML after first '='
    eq = label_string.index("=")
    return label_string, label_string[eq+1:]

def model_godoxy_parse(value):
    # godoxy parses the label value as inline YAML.
    return yaml.safe_load(value)

results = {}

for tag, line in [("OLD_base", sys.argv[1]), ("NEW_target", sys.argv[2])]:
    label_string, value = parse_value_from_compose_line(line)
    entry = {"label_string": label_string, "value_repr": repr(value)}
    try:
        parsed = model_godoxy_parse(value)
        entry["parsed_ok"] = True
        entry["parsed"] = parsed
        entry["is_mapping"] = isinstance(parsed, dict)
        if isinstance(parsed, dict):
            entry["keys"] = sorted(parsed.keys())
            entry["route"] = parsed.get("route")
            entry["auth_endpoint"] = parsed.get("auth_endpoint")
    except yaml.YAMLError as e:
        entry["parsed_ok"] = False
        entry["parse_error"] = str(e)
    results[tag] = entry

print(json.dumps(results, indent=2))
