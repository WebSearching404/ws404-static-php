"""Check dispatch inputs before any builder runs and again before publishing."""

import json
import os
import re
import sys


def parse_matrix(raw, *, publishing, spc_ref):
    try:
        minors = json.loads(raw)
    except json.JSONDecodeError:
        sys.exit("Invalid PHP version matrix")
    if not isinstance(minors, list) or not minors or not all(
        isinstance(minor, str) and re.fullmatch(r"[0-9]+\.[0-9]+", minor) for minor in minors
    ):
        sys.exit("Invalid PHP version matrix")
    if len(minors) != len(set(minors)):
        sys.exit("Duplicate PHP version in the matrix")
    if "8.6" in minors:
        # Consumers select one release tag for all supported PHP minors.
        if publishing and set(minors) != {"8.1", "8.3", "8.4", "8.6"}:
            sys.exit("Publishing PHP 8.6 requires exactly 8.1, 8.3, 8.4 and 8.6")
        # A global override cannot preserve the two distinct pins in a mixed build.
        if len(minors) > 1 and spc_ref:
            sys.exit("Leave spc-ref empty when building PHP 8.6 alongside other versions")
    return minors


if __name__ == "__main__":
    parse_matrix(os.environ["PHP_VERSIONS"], publishing=bool(os.environ["RELEASE_TAG"]),
                 spc_ref=os.environ["SPC_REF_INPUT"])
