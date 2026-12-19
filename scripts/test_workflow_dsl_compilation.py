#!/usr/bin/env python3
"""Compile negative activity contracts without connecting to Redis."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CASES = {
    "missing perform": ("class BrokenActivity; end", "exactly one perform"),
    "ambiguous perform": ('''class BrokenActivity
      def perform(input : JSON::Any, context : JoobQPro::Workflows::ActivityContext); input; end
      def perform(input : String, context : JoobQPro::Workflows::ActivityContext); input; end
    end''', "exactly one perform"),
    "untyped input": ('''class BrokenActivity
      def perform(input, context : JoobQPro::Workflows::ActivityContext); input; end
    end''', "annotate both"),
    "wrong context": ('''class BrokenActivity
      def perform(input : JSON::Any, context : Int32); input; end
    end''', "second perform argument"),
    "required constructor": ('''class BrokenActivity
      def initialize(@required : Int32); end
      def perform(input : JSON::Any, context : JoobQPro::Workflows::ActivityContext); input; end
    end''', "zero-argument constructor"),
    "input deserialization": ('''class Payload; end
    class BrokenActivity
      def perform(input : Payload, context : JoobQPro::Workflows::ActivityContext); nil; end
    end''', "from_json"),
    "output serialization": ('''class Payload; end
    class BrokenActivity
      def perform(input : JSON::Any, context : JoobQPro::Workflows::ActivityContext); Payload.new; end
    end''', "to_json"),
}


def main():
    for name, (declaration, expected) in CASES.items():
        with tempfile.NamedTemporaryFile(mode="w", suffix=".cr", prefix=".dsl_compile_", dir=ROOT) as source:
            source.write('require "./src/joobq_pro"\n' + declaration + '\nJoobQPro::Workflows::ActivityBinding.build(BrokenActivity)\n')
            source.flush()
            result = subprocess.run(["crystal", "build", source.name, "--no-codegen", "--error-trace"],
                                    cwd=ROOT, capture_output=True, text=True, timeout=90)
            output = result.stdout + result.stderr
            if result.returncode == 0 or expected not in output:
                raise RuntimeError(f"{name}: expected failure mentioning {expected!r}\n{output[-10000:]}")
            print(f"PASS {name}", flush=True)


if __name__ == "__main__":
    main()
