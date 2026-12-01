"""Stage the verified NineToothed code object and generate its C++ host ABI."""
import argparse
import hashlib
import io
import json
from pathlib import Path
import shutil
import tarfile


ARCHIVE_SHA = "3d35d7a47b3ab5b701414a9afe8164ba96a8a30f0e64f71f0d63e00ef38460ec"
CODE_SHA = "965ab0a2aaeda56549ee23da42e3026dc94a43dd880043ace6bc764074535cf2"
SOURCE_SHA = "16b869dba9f21869a9ecc90c15cd5ec814adbe7ad66979e2b84295d71918590f"
MODEL_SHA = "74c11bff524336576096993cbfcdcdc2ef4fa2fa4409df693bdcbc6c666282ae"
SYMBOL = "fl2va_h3_dense_attention_64x32_kernel"
SCALARS = dict(i32="std::int32_t", i64="std::int64_t", u32="std::uint32_t", u64="std::uint64_t")


def load_artifact(path):
    data = path.read_bytes()
    if len(data) != 9659 or hashlib.sha256(data).hexdigest() != ARCHIVE_SHA:
        raise ValueError("Unexpected H3 code-object archive digest")
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        members = archive.getmembers()
        if len(members) != 2 or {member.name for member in members} != {
            "h3_attention.hsaco", "h3_attention.json"
        } or any(not member.isfile() for member in members):
            raise ValueError("Unexpected H3 code-object archive contents")
        code = archive.extractfile("h3_attention.hsaco").read()
        metadata = json.load(archive.extractfile("h3_attention.json"))
    expected = dict(schema=1, target="gfx936", variant="64x32x4", dtype="bfloat16",
                    symbol=SYMBOL, shape_bhsd=[1, 7, 27570, 128],
                    strides_bhsd=[24702720, 128, 896, 1], minimum_alignment=16,
                    grid=[3017, 1, 1], block=[256, 1, 1], shared_bytes=16384,
                    code_sha256=CODE_SHA, source_sha256=SOURCE_SHA, model_config_sha256=MODEL_SHA,
                    hip_direct_bitwise_match=True)
    if any(metadata.get(key) != value for key, value in expected.items()):
        raise ValueError("H3 code-object metadata differs from the verified launch")
    if not code.startswith(b"\x7fELF") or hashlib.sha256(code).hexdigest() != CODE_SHA:
        raise ValueError("Unexpected H3 HSACO digest")
    return code, metadata


def generate_header(code, metadata):
    arguments = metadata["launch_arguments"]
    if not isinstance(arguments, list) or len(arguments) != 22:
        raise ValueError("Unexpected H3 launch argument count")
    if [x.get("tensor") for x in arguments[:4]] != ["q", "k", "v", "output"] or any(
        x.get("type") != "pointer" for x in arguments[:4]
    ):
        raise ValueError("Unexpected H3 tensor argument order")
    if arguments[-2:] != [
        {"name": "global_scratch", "type": "null_pointer"},
        {"name": "profile_scratch", "type": "null_pointer"},
    ]:
        raise ValueError("Unexpected H3 scratch arguments")
    declarations = []
    for index, entry in enumerate(arguments[4:-2]):
        kind, value = entry.get("type"), entry.get("value")
        if kind not in SCALARS or type(value) is not int or not 0 <= value < 2**31:
            raise ValueError(f"Unexpected H3 launch scalar: {entry}")
        declarations.append(f"    {SCALARS[kind]} scalar{index} = {value};")
    parameters = ["&q", "&k", "&v", "&output"] + [
        f"&scalar{index}" for index in range(len(declarations))
    ] + ["&global_scratch", "&profile_scratch"]
    lines = ["#pragma once", "#include <cstdint>", "", "namespace h3_candidate_image {",
             f'inline constexpr char symbol[] = "{metadata["symbol"]}";',
             f'inline constexpr char sha256[] = "{metadata["code_sha256"]}";',
             f'inline constexpr unsigned grid_x = {metadata["grid"][0]};',
             f'inline constexpr unsigned block_x = {metadata["block"][0]};',
             f'inline constexpr unsigned shared_bytes = {metadata["shared_bytes"]};',
             "alignas(16) inline constexpr unsigned char code[] = {"]
    lines.extend("    " + ", ".join(f"0x{x:02x}" for x in code[i:i + 16]) + ","
                 for i in range(0, len(code), 16))
    lines.extend(["};", "struct Arguments {", "    void *q, *k, *v, *output;",
                  *declarations, "    void *global_scratch = nullptr;", "    void *profile_scratch = nullptr;",
                  "    void *values[22] = {" + ", ".join(parameters) + "};", "};", "}", ""])
    return "\n".join(lines)


def stage(source_dir, archive, evidence):
    code, metadata = load_artifact(archive)
    cpp = source_dir / "minimax_h3_transformer.cpp"
    source = cpp.read_text()
    include = '#include "minimax_h3_transformer.hpp"'
    call = "        output = infinicore::op::mha(query, key, value, std::nullopt, scale_, false);"
    if source.count(include) != 1 or source.count(call) != 1:
        raise ValueError("Unexpected frozen H3 source")
    source = source.replace(include, include + '\n#include "h3_attention_launch.hpp"')
    source = source.replace(call, "        output = h3_candidate::attention(query, key, value, scale_);")
    (source_dir / "h3_attention_image.hpp").write_text(generate_header(code, metadata))
    shutil.copyfile(Path(__file__).with_name("h3_attention_launch.hpp"), source_dir / "h3_attention_launch.hpp")
    cpp.write_text(source)
    evidence.write_text(json.dumps(metadata, indent=2, sort_keys=True) + "\n")
    print("H3_MHA_LM_STAGE", json.dumps({"status": "PASS", "code_sha256": CODE_SHA,
          "source_sha256": SOURCE_SHA, "archive_sha256": ARCHIVE_SHA}), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source_dir", type=Path)
    parser.add_argument("archive", type=Path)
    parser.add_argument("evidence", type=Path)
    args = parser.parse_args()
    stage(args.source_dir, args.archive, args.evidence)
