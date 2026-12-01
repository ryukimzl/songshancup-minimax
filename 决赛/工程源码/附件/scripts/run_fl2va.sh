#!/bin/bash
# FL2VA：每次只做一个显式任务；无自动追加、自动回退或自动重编。
usage() {
    cat <<'HELP'
用法: bash run_fl2va.sh <build-core|build-lm|native>
任务必须显式指定；无参数时立即退出，不默认生成。
平台批作业：入口选择 run_fl2va.sh，参数填单个任务名，并保存启动配置。
native      单次完整规格：928x768、124帧、24fps、50步、带音频
build-core  干净构建 Core 与其 Python 绑定，导出独立产物；不推理
build-lm    构建 LM 绑定，导出独立产物；不构建 Core，不推理

可选环境：SHARED、PROMPT、SEED、STEPS、NUM_FRAMES、HEIGHT、WIDTH、FIRST_FRAME。
不设置时使用固定 r10 诊断候选与样例；尺寸 HEIGHT/WIDTH 必须同时指定。
复用新构建产物：SDK_ARTIFACT / SDK_ARTIFACT_SHA256；LM_ARTIFACT / LM_ARTIFACT_SHA256。
构建成功后自动登记产物，下一步骤按源码与SDK指纹复用。
native 自动保存 evaluation.json / evaluation.log；无相似度阈值或统一性能Baseline时标为待评测。
默认核对已保存参考；EVALUATION_CONFIG 可显式指定其他完整配置。
诊断：FL2VA_PROFILE=1 H3_STAGE=1 时保留 H3 分阶段计时；只用于定位热点，
不用于正式性能比较。构建产物校验通过只说明身份与文件完整，不代表正确性或参赛许可验收。
HELP
}
if [ "$#" -eq 0 ]; then
    echo 'FL2VA_TASK_REQUIRED：必须指定 build-core、build-lm 或 native；本次未启动任何任务。' >&2
    usage >&2
    exit 2
fi
case "${1:-}" in --help|-h) usage; exit 0 ;; esac
case "${1:-}" in
    --inside) [ "$#" -eq 2 ] || { usage >&2; exit 2; }
              MODE="$2" ;;
    *) [ "$#" -eq 1 ] || { usage >&2; exit 2; }
       MODE="$1"; MODE="${MODE#MODE=}"
       case "$MODE" in native|build-core|build-lm) ;;
           *) usage; exit 2 ;; esac
       if timeout --signal=TERM --kill-after=45s 2880 bash "$0" --inside "$MODE"; then
           exit 0
       else
           wrapper_rc=$?
           printf 'FL2VA_WRAPPER_EXIT rc=%s task=%s timeout_limit_seconds=2880\n' "$wrapper_rc" "$MODE" >&2
           exit "$wrapper_rc"
       fi ;;
esac
case "$MODE" in native|build-core|build-lm) ;; *) exit 2 ;; esac
set -euo pipefail
umask 002
UPLOADS="${IFAB_AFS_HOME:-$HOME}"
PERSIST="$UPLOADS/songshan"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
unset FL2VA_H3_IMAGE_SHA256 FL2VA_H3_HIP_LIBRARY
if [ "${FL2VA_H3_ATTENTION:-}" = 1 ]; then
    case "$MODE" in build-lm|native) ;; *) exit 2 ;; esac
    export FL2VA_H3_IMAGE_SHA256=965ab0a2aaeda56549ee23da42e3026dc94a43dd880043ace6bc764074535cf2
fi
SHARED="${SHARED:-/public/home/aclsylqidf/shared/MiniMax-H3}"
export SHARED
SOURCE_SHA256=b6cbebac036ccdcaeaf77a05ee4d4258d5aa0bc279e1aaf1d427f27f2e743125
SOURCE_NAME=fl2va_source_20261105_r10.tar.gz
GPUS=0,1,2,3,4,5,6,7
export GPUS
WORK=""
for base in "${TMPDIR:-}" /tmp /var/tmp; do
    [ -n "$base" ] && [ -d "$base" ] && [ -w "$base" ] || continue
    mkdir -p "$base/songshan" 2>/dev/null || continue
    WORK="$(mktemp -d "$base/songshan/fl2va.XXXXXX")" && break
done
[ -n "$WORK" ] || { echo "没有可写工作目录"; exit 2; }
mkdir -p "$WORK/tmp"
export WORK TMPDIR="$WORK/tmp" TMP="$WORK/tmp" TEMP="$WORK/tmp"
INFINI_ROOT="$WORK/.infini"
export INFINI_ROOT
mkdir -p "$PERSIST" "$WORK/validation-output"
LOG="$WORK/fl2va-job.log"
exec 3>&1 4>&2
exec >> "$LOG" 2>&1
finish() {
    compute_rc=$?
    set +e
    trap - EXIT TERM INT
    export_rc=0
    printf 'FL2VA_COMPUTE_EXIT rc=%s\n' "$compute_rc"
    if [ "$MODE" = native ] && [ ! -f "$WORK/validation-output/evaluation.json" ]; then
        python3 - "$WORK/validation-output/evaluation.json" "$compute_rc" <<'FAILED_EVALUATION_PY'
import json,pathlib,sys
pathlib.Path(sys.argv[1]).write_text(json.dumps(dict(schema=1,local_basic_gate='FAIL',
    reason='生成或准备阶段未完成',process_exit=int(sys.argv[2]),official_result='NOT_ISSUED'),ensure_ascii=False,indent=2)+'\n')
FAILED_EVALUATION_PY
        echo 'EVAL_LOCAL_BASIC_GATE FAIL：生成或准备未完成'
    fi
    exec 1>&3 2>&4
    cat "$LOG"
    stamp=$(date +%Y%m%d%H%M%S)
    if [ -d "$WORK/validation-output" ]; then
        if [ "$MODE" = build-core ] && [ "$compute_rc" -ne 0 ]; then
            # Preserve potentially useful build files without treating them as
            # an installed SDK, a successful build or a reusable Core artifact.
            python3 - "$SOURCE_SHA256" <<'PARTIAL_CORE_PY'
import hashlib,json,os,pathlib,shutil,sys
work=pathlib.Path(os.environ['WORK']);core=work/'src/InfiniCore';out=work/'validation-output'
paths={};copied={};build=core/'build'
for name in ('libinfinicore_cpp_api.so','libinfiniop.so','libinfinirt.so','libinfiniccl.so'):
    matches=list(build.rglob(name)) if build.is_dir() else []
    if len(matches)==1 and matches[0].is_file():
        dest=out/'partial-core/lib'/name;dest.parent.mkdir(parents=True,exist_ok=True)
        shutil.copyfile(matches[0],dest);paths[name]=str(matches[0].relative_to(core))
        copied[name]=hashlib.sha256(dest.read_bytes()).hexdigest()
if copied and (core/'include').is_dir():shutil.copytree(core/'include',out/'partial-core/include')
(out/'partial-core.json').write_text(json.dumps(dict(schema=1,source_archive_sha256=sys.argv[1],
    source_paths=paths,sha256=copied,status='UNVERIFIED_PARTIAL',complete_core_artifact=False,
    reason='Files captured after failure; not an installed or validated SDK; cannot register as successful Core'),indent=2)+'\n')
print('PARTIAL_CORE_CAPTURED libraries='+str(len(copied))+' status=UNVERIFIED_PARTIAL',flush=True)
PARTIAL_CORE_PY
            [ "$?" -eq 0 ] || export_rc=5
        fi
        # Console retention can truncate early output; snapshot the complete raw
        # log through the compute exit and partial-file capture before export.
        cp "$LOG" "$WORK/validation-output/fl2va-job.log" || export_rc=5
        # Export a regular archive; do not recreate AFS directories or chmod them.
        python3 - "$WORK/validation-output" "$PERSIST/fl2va-output-${stamp}.tar.gz" > "$WORK/artifact_export.log" 2>&1 <<'EXPORT_ARTIFACTS_PY'
"""Write evidence as one regular archive; do not set remote directory metadata."""
import gzip
import hashlib
import json
from pathlib import Path
import sys
import tarfile


class DigestWriter:
    def __init__(self, raw):
        self.raw=raw
        self.digest=hashlib.sha256()
        self.size=0
    def write(self, data):
        written=self.raw.write(data)
        if written!=len(data):raise OSError('short artifact write')
        self.digest.update(data)
        self.size+=written
        return written
    def flush(self):self.raw.flush()


def normalized(info):
    if not (info.isfile() or info.isdir()):
        raise ValueError('unsupported evidence entry: '+info.name)
    info.uid=info.gid=0
    info.uname=info.gname=''
    info.mode=0o755 if info.isdir() else 0o644
    info.mtime=0
    info.pax_headers={}
    return info


def export(source, target):
    source=Path(source);target=Path(target)
    if not source.is_dir():raise ValueError('missing evidence directory')
    with target.open('xb') as raw:
        writer=DigestWriter(raw)
        with gzip.GzipFile(filename='',mode='wb',fileobj=writer,compresslevel=3,mtime=0) as compressed:
            with tarfile.open(fileobj=compressed,mode='w|',format=tarfile.PAX_FORMAT) as archive:
                archive.add(str(source),arcname='validation-output',recursive=True,filter=normalized)
        writer.flush()
    return dict(path=str(target),bytes=writer.size,sha256=writer.digest.hexdigest())


def main():
    try:
        result=export(sys.argv[1],sys.argv[2])
    except (OSError,ValueError,tarfile.TarError) as exc:
        print('ARTIFACT_EXPORT_FAIL',type(exc).__name__,str(exc),flush=True)
        raise SystemExit(5)
    print('ARTIFACT_EXPORT_PASS',json.dumps(result),flush=True)


if __name__=='__main__':main()
EXPORT_ARTIFACTS_PY
        [ "$?" -eq 0 ] || export_rc=5
        cat "$WORK/artifact_export.log"
        cat "$WORK/artifact_export.log" >> "$LOG"
    fi
    if [ "$compute_rc" -eq 0 ] && [ "$export_rc" -eq 0 ] && { [ "$MODE" = build-core ] || [ "$MODE" = build-lm ]; }; then
        python3 - "$MODE" "$PERSIST" "$SOURCE_SHA256" "$WORK/artifact_export.log" <<'PUBLISH_BUILD_PY'
import datetime,json,os,pathlib,sys,uuid
mode,persist,source,log=sys.argv[1:];kind='core' if mode=='build-core' else 'lm'
lines=pathlib.Path(log).read_text().splitlines()
r=json.loads(next(line.split(' ',1)[1] for line in lines if line.startswith('ARTIFACT_EXPORT_PASS ')))
receipt=dict(schema=1,kind=kind,source_archive_sha256=source,artifact=r['path'],sha256=r['sha256'])
if kind=='lm':receipt.update(sdk_artifact=os.environ['SDK_ARTIFACT'],sdk_artifact_sha256=os.environ['SDK_ARTIFACT_SHA256'])
registration=kind
if kind=='lm' and os.getenv('FL2VA_H3_IMAGE_SHA256'):
    registration='lm-h3'
    receipt['h3_code_sha256']=os.environ['FL2VA_H3_IMAGE_SHA256']
stamp=datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%d%H%M%S%f')
target=pathlib.Path(persist)/('reproduction-'+registration+'-'+source[:12]+'-'+stamp+'-'+uuid.uuid4().hex[:6]+'.json')
with target.open('x') as f:json.dump(receipt,f);f.write('\n')
print('BUILD_REGISTERED',registration,str(target))
PUBLISH_BUILD_PY
        [ "$?" -eq 0 ] || export_rc=5
    fi
    for file in "$LOG"; do
        if [ -f "$file" ]; then
            gzip -c "$file" > "$PERSIST/fl2va-${stamp}-$(basename "$file").gz" || export_rc=5
        fi
    done
    final_rc=$compute_rc
    if [ "$final_rc" -eq 0 ] && [ "$export_rc" -ne 0 ]; then final_rc=5; fi
    if ! printf 'exit=%s compute_exit=%s export_exit=%s log_prefix=fl2va-%s\n' "$final_rc" "$compute_rc" "$export_rc" "$stamp" > "$PERSIST/fl2va-last-status.txt"; then
        export_rc=5
        if [ "$final_rc" -eq 0 ]; then final_rc=5; fi
    fi
    printf 'FL2VA_JOB_EXIT rc=%s compute_rc=%s export_rc=%s\n' "$final_rc" "$compute_rc" "$export_rc"
    exit "$final_rc"
}


trap finish EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
say() { echo "[$(date +%H:%M:%S)] $*"; echo "[$(date +%H:%M:%S)] $*" >&3; }
check_archive() { printf '%s  %s\n' "$2" "$1" | sha256sum -c -; }
echo "FL2VA_SCRIPT_VERSION=20261201-r10-h3-runtime-evidence task=$MODE"



untar() {
    mkdir -p "$2"
    tar --warning=no-unknown-keyword -xzf "$1" -C "$2" > "$WORK/.untar.out" 2>&1
    local rc=$?
    grep -v "LIBARCHIVE.xattr\|Ignoring unknown" "$WORK/.untar.out" | tail -2 || true
    return $rc
}



python3 - <<'ARGUMENTS_PY'
import os
if bool(os.getenv('HEIGHT'))!=bool(os.getenv('WIDTH')):
    raise ValueError('HEIGHT and WIDTH must be supplied together')
for key in ('HEIGHT','WIDTH'):
    if os.getenv(key) and (int(os.environ[key])<128 or int(os.environ[key])%32):
        raise ValueError(key+' must be >=128 and divisible by 32')
if int(os.getenv('STEPS','50'))<2 or int(os.getenv('NUM_FRAMES','124'))<1:
    raise ValueError('STEPS must be >=2 and NUM_FRAMES must be positive')
int(os.getenv('SEED','42'))
ARGUMENTS_PY

check_archive "$UPLOADS/$SOURCE_NAME" "$SOURCE_SHA256"
# Dependency hashes are pinned below, before any extraction or compilation.
check_archive "$UPLOADS/python_deps_base.tar.gz" 704341786e71c23ea6cb5812cc5b4af5f244e0a3bc110fcef1bdc7984250ba0b
check_archive "$UPLOADS/python_deps_models.tar.gz" 488611f264b1d126f1c0ac6ef3ccfa3de978f56e23e2fb89b220ae235d8404dd
check_archive "$UPLOADS/python_deps_metrics.tar.gz" a694cdca68d1b9d1974ce7402df60edf599b09f44f78ee0d70c777e8e98dad88
if [ "$MODE" = build-core ] || [ "$MODE" = build-lm ]; then check_archive "$UPLOADS/build_tool_xmake.tar.gz" 99df17ad8eaaba5d1e918c6915ba210b08b7931203fb6241e096e9010526f8f1; fi
check_archive "$UPLOADS/flash_attention/flash_attention.whl.part00" bfaa757e842676886c87e896e5829302a7ed9410dd3e10de12280614e89ec488
check_archive "$UPLOADS/flash_attention/flash_attention.whl.part01" 33113a801a3a34511f6db536a848221f68eddcb5a4db30a05d8d122df11970e6
check_archive "$UPLOADS/flash_attention/flash_attention.whl.part02" 1e287480287f0a187257e7fcfd50572e62dac5a9323cddce06e7cf8d5d0149a2
check_archive "$UPLOADS/flash_attention/flash_attention.whl.part03" 5c25cd0275d8da39cbc72d7b0dde24a32ea305c51b3073edb7a9599e4c76781c
check_archive "$UPLOADS/flash_attention/flash_attention.whl.part04" dcd9aed482d4b9d5e8d911de05c6449a825110f7de3aa49b9f06acd735534a24
check_archive "$UPLOADS/flash_attention/flash_attention.whl.part05" 98e8e63ea06dfd32424b935a1afc1119711d0f0f11e4c0ab7c8fe9295a3a3c50
check_archive "$UPLOADS/flash_attention/flash_attention.whl.part06" 7c4e4b3d0eb30d6a90864e780755b5496a2a35ce22ec72d877642f0b020fd3d1
check_archive "$UPLOADS/flash_attention/triton_dtk2604.whl" e397b16365da22508353ce44a45f5be82f8ee58e49853a3df06aa8f6f83d5581
if [ -z "${FIRST_FRAME:-}" ]; then check_archive "$UPLOADS/sample_first_frame.jpg" 1e71abf29876f248088a11211a350ed3d26a0c68aa34f6e45738771eb2d45a22; fi

restore_artifact() {
    # Archives written by this script contain only regular files/directories.
    local path="$1" digest="$2" kind="$3" dest="$4"
    check_archive "$path" "$digest"
    python3 - "$path" "$kind" "$dest" "$SOURCE_SHA256" <<'RESTORE_PY'
import hashlib,json,pathlib,sys,tarfile
path,kind,dest,source=sys.argv[1:]
dest=pathlib.Path(dest);dest.mkdir()
with tarfile.open(path) as t:
    members=t.getmembers()
    for m in members:
        p=pathlib.PurePosixPath(m.name)
        if p.is_absolute() or '..' in p.parts or not(m.isfile() or m.isdir()):
            raise ValueError('unsafe artifact member: '+m.name)
    t.extractall(dest)
root=dest/'validation-output'
report=json.loads((root/'build.json').read_text())
if report.get('schema')!=1 or report.get('build_pass') is not True or report['kind']!=kind or report['source_archive_sha256']!=source:
    raise ValueError('artifact source/kind mismatch')
for name,sha in report['files'].items():
    p=pathlib.PurePosixPath(name)
    if p.is_absolute() or '..' in p.parts:raise ValueError('invalid manifest path')
    if hashlib.sha256((root/name).read_bytes()).hexdigest()!=sha:
        raise ValueError('artifact checksum mismatch: '+name)
print('BUILD_ARTIFACT_IDENTITY_PASS',kind)
RESTORE_PY
}
# Resolve only successful exports for this exact source snapshot.
if [ "$MODE" != build-core ]; then
    python3 - "$MODE" "$PERSIST" "$SOURCE_SHA256" "$WORK/build-selection.json" <<'SELECT_BUILD_PY'
import json,os,pathlib,sys
mode,persist,source,target=sys.argv[1:];persist=pathlib.Path(persist)
def latest(kind):
    h3=os.getenv('FL2VA_H3_IMAGE_SHA256') if kind=='lm' else None
    registration='lm-h3' if h3 else kind
    candidates=sorted(persist.glob('reproduction-'+registration+'-'+source[:12]+'-*.json'),reverse=True)
    if not candidates:raise RuntimeError('缺少构建登记: '+registration)
    r=json.loads(candidates[0].read_text())
    if r['kind']!=kind or r['source_archive_sha256']!=source or r.get('h3_code_sha256')!=h3:
        raise ValueError('构建登记不匹配: '+registration)
    return r
sdk=os.getenv('SDK_ARTIFACT');sdk_sha=os.getenv('SDK_ARTIFACT_SHA256')
lm=os.getenv('LM_ARTIFACT');lm_sha=os.getenv('LM_ARTIFACT_SHA256')
if mode=='native' and not lm:
    r=latest('lm');lm=r['artifact'];lm_sha=r['sha256']
    if not sdk:sdk=r['sdk_artifact'];sdk_sha=r['sdk_artifact_sha256']
if not sdk:
    r=latest('core');sdk=r['artifact'];sdk_sha=r['sha256']
if not sdk_sha or (mode=='native' and not lm_sha):raise ValueError('产物需要对应 SHA256')
pathlib.Path(target).write_text(json.dumps(dict(sdk=sdk,sdk_sha=sdk_sha,lm=lm,lm_sha=lm_sha)))
SELECT_BUILD_PY
    SDK_ARTIFACT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["sdk"])' "$WORK/build-selection.json")"
    SDK_ARTIFACT_SHA256="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["sdk_sha"])' "$WORK/build-selection.json")"
    cp "$WORK/build-selection.json" "$WORK/validation-output/build-selection.json"
    export SDK_ARTIFACT SDK_ARTIFACT_SHA256
    restore_artifact "$SDK_ARTIFACT" "$SDK_ARTIFACT_SHA256" core "$WORK/sdk-import"
    mkdir -p "$INFINI_ROOT"
    cp -R "$WORK/sdk-import/validation-output/sdk/." "$INFINI_ROOT/"
    CORE_STAGED_BINDING="$WORK/sdk-import/validation-output/core-binding.so"
fi
restore_lm() {
    LM_ARTIFACT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["lm"])' "$WORK/build-selection.json")"
    LM_ARTIFACT_SHA256="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["lm_sha"])' "$WORK/build-selection.json")"
    restore_artifact "$LM_ARTIFACT" "$LM_ARTIFACT_SHA256" lm "$WORK/lm-import"
    python3 - "$WORK/lm-import/validation-output/build.json" "$INFINI_ROOT" <<'LM_SDK_PY'
import hashlib,json,os,pathlib,sys
r=json.loads(pathlib.Path(sys.argv[1]).read_text());sdk=pathlib.Path(sys.argv[2])
if r.get('h3_code_sha256')!=os.getenv('FL2VA_H3_IMAGE_SHA256'):
    raise ValueError('LM artifact was built for a different attention path')
for name,sha in r['sdk_libraries'].items():
    if hashlib.sha256((sdk/'lib'/name).read_bytes()).hexdigest()!=sha:
        raise ValueError('LM binding was built against another SDK: '+name)
LM_SDK_PY
    mkdir -p "$WORK/src/InfiniLM/python/infinilm/lib"
    cp "$WORK/lm-import/validation-output/lm-binding.so" "$WORK/src/InfiniLM/python/infinilm/lib/_infinilm.cpython-311-x86_64-linux-gnu.so"
}
set +u
if source /opt/dtk/env.sh; then
    :
else
    rc=$?
    echo "DTK 环境加载失败 rc=$rc"
    exit 2
fi
set -u
export PATH="$WORK/bin:/opt/dtk/cuda/cuda/bin:/opt/dtk/bin:${PATH:-/usr/bin:/bin}"
export LD_LIBRARY_PATH="$INFINI_ROOT/lib:/opt/dtk/cuda/cuda/lib64:/opt/dtk/lib:/opt/hyhal/lib:${LD_LIBRARY_PATH:-}"
export PYTHONPATH="$WORK/pylibs:$WORK/src/InfiniCore/python:$WORK/src/InfiniLM/python"
export PYBIND11_INCLUDE="$WORK/pylibs/pybind11/include"
if [ "$MODE" = build-core ] || [ "$MODE" = build-lm ]; then
    python_headers_archive="$(dirname -- "$0")/../tools/cpython-3.11.9-linux-amd64-headers.tar.gz"
    PYTHON_INCLUDE="$(python3 - "$python_headers_archive" "$WORK" <<'PYTHON_HEADERS_PY'
from pathlib import Path, PurePosixPath
import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import sysconfig
import tarfile

version = f"{sys.version_info.major}.{sys.version_info.minor}"
override = os.environ.get("PYTHON_INCLUDE")
candidates = [override] if override else [
    sysconfig.get_path("include"),
    sysconfig.get_path("platinclude"),
    str(Path(sys.base_prefix) / "include" / f"python{version}"),
    f"/usr/include/python{version}",
]
compiler = shutil.which("g++") or shutil.which("c++")
if not compiler:
    print("PYTHON_HEADERS_UNAVAILABLE: g++ or c++ is required", file=sys.stderr)
    sys.exit(2)

probe = f"""
#include <Python.h>
#if PY_MAJOR_VERSION != {sys.version_info.major} || PY_MINOR_VERSION != {sys.version_info.minor}
#error Python header version differs from running interpreter
#endif
#if defined(Py_DEBUG) != {int(bool(sysconfig.get_config_var("Py_DEBUG")))}
#error Py_DEBUG differs from running interpreter
#endif
#if defined(Py_TRACE_REFS) != {int(hasattr(sys, "getobjects"))}
#error Py_TRACE_REFS differs from running interpreter
#endif
static_assert(sizeof(void*) == {sysconfig.get_config_var("SIZEOF_VOID_P")}, "Python pointer size differs");
"""
failures = []


def run_checked(args, source=None):
    result = subprocess.run(args, input=source, text=True, capture_output=True, timeout=20)
    if result.returncode:
        raise ValueError((result.stderr or result.stdout).strip()[-3000:] or f"exit {result.returncode}")


def check_headers(directory):
    with (directory / "Python.h").open("rb") as header:
        if not header.read(1):
            raise ValueError("empty Python.h")
    run_checked([compiler, "-std=c++17", "-I", str(directory), "-x", "c++", "-fsyntax-only", "-"], probe)


def stage_bundled(archive, target):
    with archive.open("rb") as source:
        actual = hashlib.file_digest(source, "sha256").hexdigest()
    if actual != "bd91b6c47984cd2b87796c3b7c6979b50c14db13049a83c8f5156a5797c716e4":
        raise ValueError(f"Bundled header checksum mismatch: {archive}")
    with tarfile.open(archive, "r:gz") as bundle:
        for member in bundle:
            name = PurePosixPath(member.name)
            if (not member.isfile() or name.is_absolute() or ".." in name.parts or
                not (name.parts[0] == "python3.11" and name.suffix == ".h" or
                     member.name in ("LICENSE.txt", "PROVENANCE.json"))):
                raise ValueError(f"Unexpected bundled header archive member: {member.name}")
            output = target / name
            output.parent.mkdir(parents=True, exist_ok=True)
            with bundle.extractfile(member) as source, output.open("xb") as dest:
                shutil.copyfileobj(source, dest)
    return target / "python3.11"


def check_bundled_runtime(directory, work):
    if sys.implementation.name != "cpython" or sys.version_info[:3] != (3, 11, 9):
        raise ValueError("Bundled headers are for CPython 3.11.9")
    if (sys.platform != "linux" or platform.machine() != "x86_64" or
        sysconfig.get_config_var("SOABI") != "cpython-311-x86_64-linux-gnu"):
        raise ValueError("Bundled headers require Linux x86_64 with cpython-311-x86_64-linux-gnu SOABI")

    checks = ["static_assert(PY_MICRO_VERSION == 9);"]
    for macro in ("Py_ENABLE_SHARED", "WITH_PYMALLOC"):
        expected = bool(sysconfig.get_config_var(macro))
        checks.append(f"#if defined({macro}) != {int(expected)}\n#error {macro} does not match the interpreter\n#endif")
    for ctype, macro in (("long", "SIZEOF_LONG"), ("size_t", "SIZEOF_SIZE_T"), ("wchar_t", "SIZEOF_WCHAR_T")):
        value = int(sysconfig.get_config_var(macro))
        checks.append(f"static_assert(sizeof({ctype}) == {value} && {macro} == {value});")
    module = work / ("_fl2va_pyheaders" + sysconfig.get_config_var("EXT_SUFFIX"))
    extension = """
static PyObject* verify(PyObject*, PyObject*) {
    return Py_BuildValue("(si)", PY_VERSION, 42);
}
static PyMethodDef methods[] = {
    {"verify", verify, METH_NOARGS, nullptr},
    {nullptr, nullptr, 0, nullptr}
};
static PyModuleDef module = {
    PyModuleDef_HEAD_INIT, "_fl2va_pyheaders", nullptr, -1, methods
};
PyMODINIT_FUNC PyInit__fl2va_pyheaders(void) {
    return PyModule_Create(&module);
}
"""
    run_checked([compiler, "-std=c++17", "-I", str(directory), "-fPIC", "-shared",
                 "-x", "c++", "-", "-o", str(module)],
                probe + "\n".join(checks) + extension)
    run_checked([sys.executable, "-I", "-c",
                 "import importlib.util,sys;"
                 "s=importlib.util.spec_from_file_location('_fl2va_pyheaders',sys.argv[1]);"
                 "m=importlib.util.module_from_spec(s);s.loader.exec_module(m);"
                 "assert m.verify()==(sys.version.split()[0],42)", str(module)])


chosen = None
for value in dict.fromkeys(filter(None, candidates)):
    directory = Path(value).expanduser().absolute()
    try:
        check_headers(directory)
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        failures.append({"include": str(directory), "error": str(exc)})
    else:
        chosen = directory
        break

if chosen is None and not override:
    archive, work = map(Path, sys.argv[1:])
    try:
        directory = stage_bundled(archive, work / "cpython-headers")
        check_bundled_runtime(directory, work)
    except (OSError, ValueError, TypeError, tarfile.TarError, subprocess.TimeoutExpired) as exc:
        failures.append({"archive": str(archive), "error": str(exc)})
    else:
        print("PYTHON_HEADERS_BUNDLED version=3.11.9 smoke_import=PASS", file=sys.stderr)
        chosen = directory

if chosen is None:
    print("PYTHON_HEADERS_UNAVAILABLE", json.dumps({
        "python": sys.executable, "version": sys.version.split()[0],
        "soabi": sysconfig.get_config_var("SOABI"), "checked": failures,
    }), file=sys.stderr)
    print("Select an environment with readable CPython development headers or "
          "supply the platform-provided directory via --python-include.", file=sys.stderr)
    sys.exit(2)
print(chosen)
PYTHON_HEADERS_PY
)"
    export PYTHON_INCLUDE
    say "PYTHON_HEADERS_OK include=$PYTHON_INCLUDE"
fi
if [ "$MODE" = build-core ]; then
    FL2VA_DTK_CXX_FLAG="$(python3 - /opt/dtk/cuda/cuda/bin/nvcc /opt/dtk/llvm/bin/clang++ "$WORK" <<'DTK_CXX_PROBE_PY'
from pathlib import Path
import json
import shutil
import subprocess
import sys

nvcc, clangxx, work = map(Path, sys.argv[1:])
source = work / "dtk-stdlib-probe.cu"
output = work / "dtk-stdlib-probe.o"
report = work / "validation-output/dtk-stdlib-probe.log"
host_probe = """#include <cstddef>
#include <cmath>
#include <type_traits>
#include <vector>
static_assert(std::is_same<decltype(std::sqrt(1.0)), double>::value, "C++ standard library");
std::vector<double> dtk_stdlib_probe(double x) { return {std::sqrt(x)}; }
"""
host_source = work / "dtk-stdlib-probe.cc"
host_source.write_text(host_probe)
source.write_text(host_probe + """
// Non-model smoke kernel to exercise device code generation and linking.
__global__ void dtk_device_link_probe(int *value) { *value = 1; }
""")
host = shutil.which("g++")
if not host:
    print("DTK_CXX_HOST_HEADERS_UNAVAILABLE: g++ is missing", file=sys.stderr)
    sys.exit(2)

def run(args):
    try:
        result = subprocess.run(args, capture_output=True, text=True, timeout=40)
        transcript = result.stdout + result.stderr
        success = result.returncode == 0
    except (OSError, subprocess.TimeoutExpired) as exc:
        transcript = str(exc)
        success = False
    with report.open("a") as log:
        log.write(json.dumps(args) + "\n" + transcript + "\n")
    return success, transcript

success, transcript = run([host, "-std=c++17", "-fsyntax-only", str(host_source)])
if not success:
    print(f"DTK_CXX_HOST_HEADERS_UNAVAILABLE compiler={host}\n{transcript[-4500:]}", file=sys.stderr)
    sys.exit(2)

def try_compile(flags):
    # Both drivers must accept the same host GCC installation. xmake compiles
    # normal host .cc files with DTK clang++ in the Hygon targets as well.
    host_object = work / "dtk-stdlib-host.o"
    host_object.unlink(missing_ok=True)
    success, transcript = run([str(clangxx), "-v", "-std=c++17", "-fPIC",
                               *flags, "-c", str(host_source), "-o", str(host_object)])
    if not success or not host_object.is_file():
        return False, f"driver=clang++ path={clangxx}\n{transcript}"

    output.unlink(missing_ok=True)
    success, transcript = run([str(nvcc), "-v", "-std=c++17", "-arch=gfx936",
                               *flags, "-c", str(source), "-o", str(output)])
    return success and output.is_file(), f"driver=nvcc path={nvcc}\n{transcript}"

success, transcript = try_compile([])
if success:
    print("DTK_CXX_PREFLIGHT_PASS mode=default drivers=clang++,nvcc", file=sys.stderr)
    sys.exit(0)

print(f"DTK_CXX_DEFAULT_FAILED\n{transcript[:300]}\n{transcript[-4500:]}", file=sys.stderr)
success, libgcc_result = run([host, "-print-libgcc-file-name"])
flags = []
if success:
    libgcc = Path(libgcc_result.strip())
    if libgcc.is_absolute() and libgcc.is_file():
        gcc_install = libgcc.resolve().parent
        flags.append(f"--gcc-install-dir={gcc_install}")
        for ancestor in gcc_install.parents:
            if ancestor.name in ("lib", "lib32", "lib64"):
                flags.append(f"--gcc-toolchain={ancestor.parent}")
                break

for flag in flags:
    success, transcript = try_compile([flag])
    if success:
        print(f"DTK_CXX_PREFLIGHT_PASS mode=explicit-gcc drivers=clang++,nvcc flag={flag}", file=sys.stderr)
        print(flag)
        sys.exit(0)
    print(f"DTK_CXX_GCC_FLAG_FAILED flag={flag}\n{transcript[:300]}\n{transcript[-3500:]}", file=sys.stderr)
print("DTK_CXX_PREFLIGHT_FAILED: DTK clang++ and nvcc could not both compile the C++ standard-library probe",
      file=sys.stderr)
sys.exit(2)
DTK_CXX_PROBE_PY
)"
    export FL2VA_DTK_CXX_FLAG
    say "DTK_CXX_PREFLIGHT_OK flag=${FL2VA_DTK_CXX_FLAG:-default}"
fi
export XMAKE_ROOT=y XMAKE_GLOBALDIR="$WORK/.xmake" NINETOOTHED_ARCH=gfx936
export ROCM_PATH=/opt/dtk HIP_PATH=/opt/dtk/hip
export MIOPEN_DISABLE_CACHE=1
export HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1
unset MIOPEN_FIND_MODE HIP_LAUNCH_BLOCKING AMD_SERIALIZE_KERNEL
unset H3_FP H3_TRACE H3_CONDITION_TRACE H3_CONDITION_TRACE_RUN H3_CONDITION_TRACE_DIR
unset H3_CONDITION_CAPTURE H3_CONDITION_CAPTURE_RUN H3_CONDITION_CAPTURE_DIR H3_CONDITION_CAPTURE_DETAIL
# H3_STAGE is diagnostic-only and off by default. FL2VA_PROFILE=1 is the
# explicit opt-in used for the one hotspot-profiling run; never set it for a
# formal timing comparison.
if [ "${FL2VA_PROFILE:-}" != 1 ]; then unset H3_STAGE; fi
# Historical workspace/collective environment settings are not a correctness fix.
untar "$UPLOADS/$SOURCE_NAME" "$WORK"
find "$WORK/src" -name '._*' -delete
for part in python_deps_base python_deps_models python_deps_metrics; do untar "$UPLOADS/$part.tar.gz" "$WORK/$part"; done
python3 - "$WORK" "$MODE" "$(dirname -- "$0")/../tools/http2-wheels.zip" <<'WHEELS'
from pathlib import Path
import hashlib,io,sys,zipfile

workspace, mode, http2_bundle = sys.argv[1:]
work=Path(workspace);target=work/'pylibs';target.mkdir()
for part in ('python_deps_base','python_deps_models','python_deps_metrics'):
    for p in sorted((work/part).glob('*.whl')):
        if p.name.startswith(('._','torchvision')):continue
        with zipfile.ZipFile(p) as z:z.extractall(target)
if mode == 'native':
    # httpcore detects platform h2 even when that copy cannot be read.
    # Stage the complete HTTP/2 dependency chain ahead of site-packages.
    data = Path(http2_bundle).read_bytes()
    expected = '89a22a07c611f42a7ebc6f94d82e83e803379324d68fcc2535134a48537335da'
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError('offline HTTP/2 wheel bundle identity differs')
    with zipfile.ZipFile(io.BytesIO(data)) as bundle:
        for name in bundle.namelist():
            with zipfile.ZipFile(io.BytesIO(bundle.read(name))) as wheel:
                wheel.extractall(target)
    print('HTTP2_WHEELS_READY h2=4.3.0 hpack=4.1.0 hyperframe=6.1.0')
vision=work/'src/validation/deps/torchvision-0.24.0-cp311-cp311-linux_x86_64.whl'
if hashlib.sha256(vision.read_bytes()).hexdigest()!='71b388edcd7326de3fbdd3a2cc0176943443e18b0c6643050fe436b199f47855':
    raise ValueError('validated torchvision wheel identity differs')
with zipfile.ZipFile(vision) as z:
    if z.testzip() is not None:raise ValueError('torchvision wheel corrupt')
    z.extractall(target)
print('WHEELS_READY validated_torchvision_reused')
WHEELS
# NineToothed build tooling needs Triton. FlashAttention is loaded only by
# runtime SDPA and its extension need not be unpacked to compile either binding.
python3 - "$WORK" "$UPLOADS/flash_attention/triton_dtk2604.whl" <<'TRITON_PY'
from pathlib import Path
import sys,zipfile
work, wheel = map(Path, sys.argv[1:])
if wheel.stat().st_size != 105484167:
    raise ValueError('dependency size mismatch: '+str(wheel))
with zipfile.ZipFile(wheel) as archive:
    archive.extractall(work/'pylibs')
TRITON_PY
say "TRITON_READY"

if [ "$MODE" = native ]; then
    say "FLASH_ATTENTION_STAGE_BEGIN"
    cat "$UPLOADS"/flash_attention/flash_attention.whl.part0{0,1,2,3,4,5,6} > "$WORK/flash_attn.whl"
    FA_SO_PATH="$(python3 - "$WORK" <<'FLASH_PY'
from pathlib import Path
import errno,hashlib,json,os,resource,sys,zipfile

work = Path(sys.argv[1])
wheel = work/'flash_attn.whl'
if wheel.stat().st_size != 658898543:
    raise ValueError('dependency size mismatch: '+str(wheel))
with zipfile.ZipFile(wheel) as archive:
    extensions = [member for member in archive.infolist()
                  if '/' not in member.filename and member.filename.startswith('flash_attn_2_cuda')
                  and member.filename.endswith('.so')]
    if len(extensions) != 1:
        raise ValueError('expected one flash attention extension')
    extension = extensions[0]
    staged = work/'pylibs'/extension.filename
    shared_option = os.getenv('FL2VA_FLASH_ATTN_SO')
    shared = None
    if shared_option:
        shared = Path(shared_option).resolve(strict=True)
        if not shared.is_file() or shared.stat().st_size != extension.file_size:
            raise ValueError(f'FlashAttention extension must be a regular file with {extension.file_size} bytes: {shared}')
        expected = 'a56d9b54127d86777b55b41e06b55d246897f7ea202048af8413d9d65f1f4395'
        with shared.open('rb') as source:
            digest = hashlib.file_digest(source, 'sha256').hexdigest()
        if digest != expected:
            raise ValueError(f'FlashAttention extension SHA256 mismatch: {shared}; found {digest}')
    limit, hard_limit = resource.getrlimit(resource.RLIMIT_FSIZE)
    for member in archive.infolist():
        if shared is not None and member == extension:
            continue
        if limit != resource.RLIM_INFINITY and member.file_size > limit:
            raise OSError(errno.EFBIG, f'{member.filename} needs {member.file_size} bytes; '
                          f'RLIMIT_FSIZE={limit} hard_limit={hard_limit}. '
                          'Ask the platform admin for a compatible environment or the original extension for --flash-attn-so.')
        try:
            archive.extract(member, work/'pylibs')
        except OSError as exc:
            if exc.errno == errno.EFBIG:
                raise OSError(errno.EFBIG, f'{member.filename} needs {member.file_size} bytes; '
                              f'RLIMIT_FSIZE={limit} hard_limit={hard_limit}; destination={work / "pylibs"}') from exc
            raise
    if shared is not None:
        staged.symlink_to(shared)
        print('FLASH_ATTENTION_SHARED_VERIFIED', json.dumps(dict(
            path=str(shared), bytes=extension.file_size, sha256=digest)), file=sys.stderr, flush=True)
print(staged)
FLASH_PY
)"
    export FA_SO_PATH
    say "FLASH_ATTENTION_STAGE_DONE"
else
    say "FLASH_ATTENTION_STAGE_SKIPPED task=$MODE"
fi

if [ "$MODE" = build-core ] || [ "$MODE" = build-lm ]; then
    untar "$UPLOADS/build_tool_xmake.tar.gz" "$WORK/bin"
    chmod +x "$WORK/bin/xmake"
    "$WORK/bin/xmake" g --network=private
    if [ "$MODE" = build-core ]; then
        cd "$WORK/src/InfiniCore"
        mkdir -p "$WORK/bin/dtk-trace"
        export FL2VA_NVCC_WRAPPER="$WORK/bin/dtk-trace/nvcc"
        cat > "$FL2VA_NVCC_WRAPPER" <<'DTK_NVCC_WRAPPER_SH'
#!/bin/bash
# Preserve the real DTK driver's return code and its verbose failure output.
set -u
compiler=/opt/dtk/cuda/cuda/bin/nvcc
source_file=
compile_only=0
for argument in "$@"; do
    case "$argument" in
        -c|--compile) compile_only=1 ;;
        *.cu) source_file="$argument" ;;
    esac
done
if [ "$compile_only" -eq 0 ] || [ -z "$source_file" ]; then
    exec "$compiler" "$@"
fi

logfile="$(mktemp "$WORK/tmp/dtk-nvcc.XXXXXX")" || exit 2
trap 'rm -f -- "$logfile"' EXIT
{
    printf 'source=%q\ncommand=' "$source_file"
    printf '%q ' "$compiler" -v "$@"
    printf '\n'
} > "$logfile"
if "$compiler" -v "$@" >> "$logfile" 2>&1; then
    exit 0
else
    status=$?
fi

failure_dir="$WORK/validation-output/dtk-cuda-failures"
mkdir -p "$failure_dir"
saved="$failure_dir/$(basename -- "$source_file").$(basename -- "$logfile").log"
if cp "$logfile" "$saved"; then
    printf 'DTK_CUDA_COMPILE_FAILED source=%s rc=%s evidence=%s\n'         "$source_file" "$status" "${saved#"$WORK/validation-output/"}" >&2
else
    printf 'DTK_CUDA_COMPILE_FAILED source=%s rc=%s evidence=copy-failed\n' "$source_file" "$status" >&2
fi
tail -c 6000 "$logfile" >&2
exit "$status"
DTK_NVCC_WRAPPER_SH
        chmod +x "$FL2VA_NVCC_WRAPPER"
        patch --batch --forward -p1 <<'DTK_CXX_XMAKE_PATCH'
--- a/xmake/hygon.lua
+++ b/xmake/hygon.lua
@@ -62,7 +62,7 @@
     set_toolset("cc"  , "clang"  )
     set_toolset("cxx" , "clang++")
     local nvcc_path = resolve_hygon_cuda_tool("nvcc")
-    set_toolset("cu"  , nvcc_path)
+    set_toolset("cu"  , os.getenv("FL2VA_NVCC_WRAPPER") or nvcc_path)
     set_toolset("culd", nvcc_path)
     set_toolset("cu-ccbin", "$(env CXX)", "$(env CC)")
 toolchain_end()
@@ -71,6 +71,11 @@
     -- Fix the deprecated warning by using add_orders
     add_orders("cuda.env", "hygon.env")
     after_load(function (target)
+        local gcc_flag = os.getenv("FL2VA_DTK_CXX_FLAG")
+        if gcc_flag and gcc_flag ~= "" then
+            target:add("cuflags", gcc_flag, {force = true})
+            target:add("cxxflags", gcc_flag, {force = true})
+        end
         -- This logic to remove CUDA-specific libs is correct and can remain
         local old = target:get("syslinks") or {}
         local new = {}
@@ -138,7 +143,7 @@
     add_cxflags("-fPIC")
     add_cxxflags("-fPIC")
 
-    add_cuflags("-arch=" .. HYGON_ARCH)
+    add_cuflags("-arch=" .. HYGON_ARCH, {force = true})
     
     -- Keep CPU descriptors available because ENABLE_CPU_API is enabled globally.
     add_files("../src/infiniop/devices/cpu/*.cc", "../src/infiniop/ops/*/cpu/*.cc", "../src/infiniop/reduce/cpu/*.cc")
@@ -154,6 +159,17 @@
     remove_files("../src/infiniop/ops/dist/nvidia/*.cu")
     remove_files("../src/infiniop/ops/gptq_qyblas_gemm/nvidia/*.cu")
     remove_files("../src/infiniop/ops/histc/nvidia/*.cu")
+    -- These complete CUDA sources are disabled by their backend guards.
+    remove_files(
+        "../src/infiniop/ops/awq_marlin_gemm/nvidia/awq_marlin_gemm_nvidia.cu",
+        "../src/infiniop/ops/awq_marlin_repack/nvidia/awq_marlin_repack_nvidia.cu",
+        "../src/infiniop/ops/gptq_marlin_repack/nvidia/gptq_marlin_repack_nvidia.cu",
+        "../src/infiniop/ops/moe_align/nvidia/moe_align_nvidia.cu",
+        "../src/infiniop/ops/moe_fused_dense/nvidia/moe_fused_dense_nvidia.cu",
+        "../src/infiniop/ops/moe_fused_gate/nvidia/moe_fused_gate_nvidia.cu",
+        "../src/infiniop/ops/moe_sum/nvidia/moe_sum_nvidia.cu",
+        "../src/infiniop/ops/prepare_moe_input/nvidia/prepare_moe_input_nvidia.cu"
+    )
     remove_files("../src/infiniop/ops/quant/per_tensor_quant_int8/nvidia/*.cu")
     if has_config("ninetoothed") then
         -- NineToothed's CUDA backend emits plain CUDA C kernels, which DTK's
@@ -190,7 +206,7 @@
     add_cxflags("-fPIC")
     add_cxxflags("-fPIC")
 
-    add_cuflags("-arch=" .. HYGON_ARCH)
+    add_cuflags("-arch=" .. HYGON_ARCH, {force = true})
     
     add_files("../src/infinirt/cuda/*.cu")
 target_end()
@@ -223,10 +239,7 @@
         add_cxflags("-fPIC")
         add_cxxflags("-fPIC")
 
-        -- 添加海光DCU特定的编译标志
-        -- 检测实际GPU架构，如果未指定则默认使用gfx906
-        local hygon_arch = os.getenv("HYGON_ARCH") or "gfx906"
-        add_cuflags("-arch=" .. hygon_arch)
+        add_cuflags("-arch=" .. HYGON_ARCH, {force = true})
 
         -- 使用NCCL (NVIDIA Collective Communications Library)
         add_links("nccl")
DTK_CXX_XMAKE_PATCH
        # The batch runtime may deny POSIX semaphore creation. Keep both
        # generation loops in this process while using the original lowering.
        say "BUILD_PHASE_BEGIN ntops-serial"
        patch --batch --forward -p1 <<'NTOPS_SERIAL_PATCH'
--- a/scripts/build_ntops.py
+++ b/scripts/build_ntops.py
@@ -1,4 +1,3 @@
-import concurrent.futures
 import importlib
 import os
 import pathlib
@@ -22,26 +21,18 @@
 def _find_and_build_ops():
     ops_path = SRC_DIR_PATH / "infiniop" / "ops"
 
-    with concurrent.futures.ProcessPoolExecutor() as executor:
-        futures = []
+    for op_dir in sorted(ops_path.iterdir()):
+        ninetoothed_path = op_dir / "ninetoothed"
+        if not ninetoothed_path.is_dir():
+            continue
+        if SELECTED_OPS and op_dir.name not in SELECTED_OPS:
+            continue
+        if not (ninetoothed_path / "build.py").exists():
+            continue
 
-        for op_dir in ops_path.iterdir():
-            ninetoothed_path = op_dir / "ninetoothed"
-
-            if not ninetoothed_path.is_dir():
-                continue
-
-            if SELECTED_OPS and op_dir.name not in SELECTED_OPS:
-                continue
-
-            build_file = ninetoothed_path / "build.py"
-            if not build_file.exists():
-                continue
-
-            futures.append(executor.submit(_build, ninetoothed_path))
-
-        for future in concurrent.futures.as_completed(futures):
-            future.result()
+        print(f"NTOPS_GENERATE_BEGIN {op_dir.name}", flush=True)
+        _build(ninetoothed_path)
+        print(f"NTOPS_GENERATE_DONE {op_dir.name}", flush=True)
 
 
 def _build(ninetoothed_path):
--- a/src/infiniop/ninetoothed/build.py
+++ b/src/infiniop/ninetoothed/build.py
@@ -1,4 +1,3 @@
-import concurrent.futures
 import functools
 import inspect
 import itertools
@@ -29,7 +28,6 @@
     r'extern\s+"C"\s+int\s+(launch_\w+)\s*\((.*?)\)\s*\{', re.DOTALL
 )
 
-_TENSOR_PARAMETER_PATTERN = re.compile(r"tensor_(\d+)_(size|stride)_(\d+)")
 
 
 def build(premake, constexpr_param_grid, caller, op_name, output_dir):
@@ -43,25 +41,14 @@
 
     write_header(output_dir)
 
-    with concurrent.futures.ProcessPoolExecutor() as executor:
-        futures = []
-
-        for combination in tuple(
-            _generate_param_value_combinations(constexpr_param_grid)
-        ):
-            future = executor.submit(
-                _make, premake, combination, caller, op_name, output_dir
-            )
-
-            futures.append(future)
-
-        for future in concurrent.futures.as_completed(futures):
-            header, param_names, combination, launch = future.result()
-
-            headers.append(header)
-            all_param_names.append(param_names)
-            combinations.append(combination)
-            launches.append(launch)
+    for combination in _generate_param_value_combinations(constexpr_param_grid):
+        header, param_names, combination, launch = _make(
+            premake, combination, caller, op_name, output_dir
+        )
+        headers.append(header)
+        all_param_names.append(param_names)
+        combinations.append(combination)
+        launches.append(launch)
 
     includes = "\n".join(f'#include "{header}"' for header in headers)
 
@@ -122,7 +109,7 @@
 
     kernel_name = f"{op_name}_{_generate_suffix(combination.values())}"
 
-    lower_kernel(
+    artifact = lower_kernel(
         arrangement,
         application,
         tensors,
@@ -141,10 +128,14 @@
     header = _write_launch_declaration(output_dir, kernel_name, launch_name, parameters)
 
     param_names = ("stream",) + tuple(inspect.signature(application).parameters.keys())
+    launch_abi = artifact.metadata["launch_abi"]
+    if tuple(launch_abi["public_args"]) != param_names[1:]:
+        raise ValueError(f"Unexpected public launch arguments for {kernel_name}")
+    launch_arguments = _launch_arguments(parameters, launch_abi)
     launch = (
         f"    if ({_generate_condition(combination)})\n"
         f"        return {launch_name}"
-        f"({', '.join(_launch_arguments(parameters, param_names[1:]))});"
+        f"({', '.join(launch_arguments)});"
     )
 
     return header, param_names, combination, launch
@@ -192,38 +183,28 @@
     return header_path.name
 
 
-def _launch_arguments(parameters, tensor_names):
-    """Translate the generated parameter list into dispatcher expressions.
-
-    The CUDA backend emits tensor pointers followed by each tensor's sizes and
-    strides, with the stream last; ``NineToothedTensor`` carries exactly that
-    information, so the dispatcher can forward it positionally using the
-    application's own parameter names.
-    """
+def _launch_arguments(parameters, launch_abi):
+    """Bind the emitted C arguments to their public tensors by ABI identity."""
+    public_args = set(launch_abi["public_args"])
+    bindings = {binding["name"]: binding for binding in launch_abi["kernel_args"]}
     arguments = []
-    tensor_index = 0
-
     for type_name, name in parameters:
-        if "*" in type_name:
-            arguments.append(
-                f"static_cast<{type_name}>({tensor_names[tensor_index]}.data)"
-            )
-            tensor_index += 1
-            continue
-
-        if name == "stream":
+        if type_name == "cudaStream_t":
             arguments.append("reinterpret_cast<cudaStream_t>(stream)")
             continue
 
-        match = _TENSOR_PARAMETER_PATTERN.search(name)
-
-        if match is None:
-            raise ValueError(f"Cannot map launch parameter `{name}` to a tensor.")
-
-        index, kind, axis = match.groups()
-        field = "shape" if kind == "size" else "strides"
-        arguments.append(f"{tensor_names[int(index)]}.{field}[{axis}]")
-
+        binding = bindings.get(name)
+        if binding is None or binding["source"] not in public_args:
+            raise ValueError(f"Cannot bind launch parameter {name!r}: {binding}")
+        source, kind = binding["source"], binding["kind"]
+        if kind == "tensor" and "*" in type_name:
+            pointer_type = type_name.replace("__restrict__", "").strip()
+            arguments.append(f"static_cast<{pointer_type}>({source}.data)")
+        elif kind in {"shape", "stride"}:
+            field = "shape" if kind == "shape" else "strides"
+            arguments.append(f"{source}.{field}[{binding['dim']}]")
+        else:
+            raise ValueError(f"Unsupported launch parameter {name!r}: {binding}")
     return arguments
 
 
NTOPS_SERIAL_PATCH
        PYTHONPATH="src:$WORK/src/ntops/src:$WORK/src/ninetoothed/src:$WORK/pylibs" \
          NINETOOTHED_OPS=relu,swiglu,kv_caching python3 scripts/build_ntops.py
        say "BUILD_PHASE_DONE ntops-serial"
        "$WORK/bin/xmake" f -y -cv --hygon-dcu=y --hygon-arch=gfx936 \
            --cuda=/opt/dtk/cuda/cuda --ccl=y --aten=y --ninetoothed=y --omp=n
        "$WORK/bin/xmake" --version > "$WORK/validation-output/xmake-version.txt"
        say "BUILD_PHASE_BEGIN core-graph target=_infinicore"
        # _infinicore -> infinicore_cpp_api -> infiniop/infinirt/infiniccl.
        # Build the complete dependency graph once, before installing headers.
        core_build_jobs="$(nproc)"
        if [ "$core_build_jobs" -gt 4 ]; then core_build_jobs=4; fi
        say "CORE_BUILD_CONFIG arch=gfx936 jobs=$core_build_jobs"
        "$WORK/bin/xmake" build -v -j "$core_build_jobs" _infinicore
        say "BUILD_PHASE_DONE core-graph"
        say "BUILD_PHASE_BEGIN core-install"
        # Only install graph members; default test/utility targets were not built.
        for target in infinirt infiniop infiniccl infinicore_cpp_api _infinicore; do
            "$WORK/bin/xmake" install -y "$target"
        done
        say "BUILD_PHASE_DONE core-install"
    else
        cd "$WORK/src/InfiniLM"
        if [ -n "${FL2VA_H3_IMAGE_SHA256:-}" ]; then
            python3 "$SCRIPT_DIR/../tools/h3_attention_prepare.py" csrc/models/minimax_h3 \
                "$PERSIST/h3-attention-gfx936-64x32x4-1796094058258942186.tar.gz" \
                "$WORK/validation-output/h3_attention_image.json"
        fi
        "$WORK/bin/xmake" f -y -cv
        "$WORK/bin/xmake" build -j "$(nproc)" _infinilm
        "$WORK/bin/xmake" install -y _infinilm
    fi
    # Export plain files, dereferencing local SDK symlinks before packaging.
    python3 - "$MODE" "$SOURCE_SHA256" <<'BUILD_MANIFEST_PY'
import hashlib,json,os,pathlib,shutil,sys
work=pathlib.Path(os.environ['WORK']);out=work/'validation-output'
sdk=pathlib.Path(os.environ['INFINI_ROOT']);kind='core' if sys.argv[1]=='build-core' else 'lm'
libraries={n:hashlib.sha256((sdk/'lib'/n).read_bytes()).hexdigest() for n in
           ('libinfinicore_cpp_api.so','libinfiniop.so','libinfinirt.so','libinfiniccl.so')}
if kind=='core':
    for sub in ('include','lib'):shutil.copytree(sdk/sub,out/'sdk'/sub)
    matches=list((work/'src/InfiniCore/python/infinicore/lib').glob('_infinicore*.so'))
else:matches=list((work/'src/InfiniLM/python/infinilm/lib').glob('_infinilm*.so'))
if len(matches)!=1:raise ValueError('expected exactly one built Python binding')
shutil.copyfile(matches[0],out/(kind+'-binding.so'))
files={str(p.relative_to(out)):hashlib.sha256(p.read_bytes()).hexdigest()
       for p in out.rglob('*') if p.is_file()}
report=dict(schema=1,kind=kind,source_archive_sha256=sys.argv[2],sdk_libraries=libraries,
            files=files,build_pass=True,numerical_validation_pass=False)
if kind=='lm' and os.getenv('FL2VA_H3_IMAGE_SHA256'):
    report['h3_code_sha256']=os.environ['FL2VA_H3_IMAGE_SHA256']
(out/'build.json').write_text(json.dumps(report,indent=2)+'\n')
print('BUILD_ONLY_PASS',kind,'numerical_validation_pass=false')
BUILD_MANIFEST_PY
    say "BUILD_ONLY_DONE：不自动推理；数值与稳定性仍需验证"
    exit 0
fi

mkdir -p "$WORK/src/InfiniCore/python/infinicore/lib"
cp "$CORE_STAGED_BINDING" "$WORK/src/InfiniCore/python/infinicore/lib/_infinicore.cpython-311-x86_64-linux-gnu.so"
restore_lm
export FL2VA_TASK="$MODE" FL2VA_SOURCE_SHA256="$SOURCE_SHA256"
# The platform may restrict procfs while allowing ordinary loader introspection.
patch --batch --forward -d "$WORK/src" -p1 <<'SDK_LOADER_PATCH'
--- a/validation/native_runtime.py
+++ b/validation/native_runtime.py
@@ -1,4 +1,5 @@
 """Collect comparison prerequisites without loading neural network weights."""
+import ctypes
 import hashlib
 import importlib.metadata as md
 import importlib.util
@@ -7,6 +8,32 @@
 from pathlib import Path
 import platform
 import sys
+
+
+def loaded_library_paths():
+    # The first two fields of glibc's dl_phdr_info on Linux x86_64.
+    class DlPhdrInfo(ctypes.Structure):
+        _fields_ = [('dlpi_addr', ctypes.c_size_t), ('dlpi_name', ctypes.c_char_p)]
+
+    callback_type = ctypes.CFUNCTYPE(
+        ctypes.c_int, ctypes.POINTER(DlPhdrInfo), ctypes.c_size_t, ctypes.c_void_p)
+    names = []
+
+    @callback_type
+    def collect(info, size, _data):
+        if size < ctypes.sizeof(DlPhdrInfo):
+            return 1
+        name = info.contents.dlpi_name
+        if name:
+            names.append(name)
+        return 0
+
+    iterate = ctypes.CDLL(None).dl_iterate_phdr
+    iterate.argtypes = (callback_type, ctypes.c_void_p)
+    iterate.restype = ctypes.c_int
+    if iterate(collect, None) != 0:
+        raise RuntimeError('dl_iterate_phdr did not complete SDK library inspection')
+    return [Path(os.fsdecode(name)) for name in names]
 
 
 def main():
@@ -35,13 +62,25 @@
                             arch=getattr(p, 'gcnArchName', None)))
     if len(devices) != 8 or any((d['arch'] or '').split(':')[0] != 'gfx936' for d in devices):
         raise RuntimeError('expected eight validated gfx936 devices')
-    maps = Path('/proc/self/maps').read_text().splitlines()
+    paths = loaded_library_paths()
     loaded_libraries = {}
     for name in ('libinfinicore_cpp_api.so', 'libinfiniop.so', 'libinfinirt.so'):
-        loaded = {Path(line.split()[-1]).resolve() for line in maps if '/' + name in line}
-        if not loaded or any(sdk not in path.parents for path in loaded):
-            raise RuntimeError('unexpected loaded SDK library: ' + name + ' ' + str(loaded))
-        loaded_libraries[name] = sorted(map(str, loaded))
+        expected = (sdk / 'lib' / name).resolve(strict=True)
+        loaded = {path.resolve() for path in paths if path.name == name or path.name.startswith(name + '.')}
+        if sdk not in expected.parents or loaded != {expected}:
+            raise RuntimeError(f'unexpected loaded SDK library: {name}; expected={expected}; loaded={sorted(map(str, loaded))}')
+        loaded_libraries[name] = [str(expected)]
+    print('SDK_LOADED_LIBRARIES_PASS method=dl_iterate_phdr', flush=True)
+    if os.getenv('FL2VA_H3_IMAGE_SHA256'):
+        from triton.backends.amd.driver import _get_path_to_hip_runtime_dylib
+
+        hip_path = str(Path(_get_path_to_hip_runtime_dylib()).absolute())
+        hip_library = ctypes.CDLL(hip_path)
+        for symbol in ('hipModuleLoadData', 'hipModuleGetFunction',
+                       'hipModuleLaunchKernel', 'hipModuleUnload'):
+            getattr(hip_library, symbol)
+        (work / 'h3-hip-library.txt').write_text(hip_path + '\n')
+        print('H3_MHA_HIP_RESOLVED', hip_path, flush=True)
     libraries = {n: hashlib.sha256((sdk / 'lib' / n).read_bytes()).hexdigest() for n in
                  ('libinfinicore_cpp_api.so', 'libinfiniop.so', 'libinfinirt.so', 'libinfiniccl.so')}
     processor = Qwen3VLProcessor.from_pretrained(str(model / 'diffusers/processor'), local_files_only=True)
@@ -63,6 +102,7 @@
     report = dict(python=sys.version, torch=torch.__version__, hip=torch.version.hip,
                   packages={name: md.version(name) for name in names}, devices=devices,
                   sdk_libraries=libraries, loaded_libraries=loaded_libraries,
+                  loaded_library_source='dl_iterate_phdr',
                   lm_binding_sha256=hashlib.sha256(Path(_infinilm.__file__).read_bytes()).hexdigest(),
                   torchvision_path=torchvision.__file__, flash_plugin_path=flash_attn_2_cuda.__file__,
                   processor_class=type(processor).__name__,
SDK_LOADER_PATCH
python3 "$WORK/src/validation/native_runtime.py"
if [ -n "${FL2VA_H3_IMAGE_SHA256:-}" ]; then
    check_archive "$SHARED/diffusers/transformer/config.json" 74c11bff524336576096993cbfcdcdc2ef4fa2fa4409df693bdcbc6c666282ae
    FL2VA_H3_HIP_LIBRARY="$(cat "$WORK/h3-hip-library.txt")"
    export FL2VA_H3_HIP_LIBRARY
fi
DEFAULT_STEPS=50; DEFAULT_HEIGHT=928; DEFAULT_WIDTH=768

STEPS="${STEPS:-$DEFAULT_STEPS}"
HEIGHT="${HEIGHT:-$DEFAULT_HEIGHT}"; WIDTH="${WIDTH:-$DEFAULT_WIDTH}"
FIRST_FRAME="${FIRST_FRAME:-$UPLOADS/sample_first_frame.jpg}"
[ -r "$FIRST_FRAME" ] || { say "首帧不可读：$FIRST_FRAME"; exit 2; }
ARGS=(--gpus="$GPUS" --height="$HEIGHT" --width="$WIDTH" --steps="$STEPS" --seed="${SEED:-42}")

cd "$WORK/src/InfiniLM"
python3 - "$MODE" "$FIRST_FRAME" "$HEIGHT" "$WIDTH" "$STEPS" <<'CONFIG_PY'
import hashlib,json,os,pathlib,sys
path=pathlib.Path(sys.argv[2])
report=dict(task=sys.argv[1],first_frame_sha256=hashlib.sha256(path.read_bytes()).hexdigest(),
            height=int(sys.argv[3]),width=int(sys.argv[4]),steps=int(sys.argv[5]),
            frames=int(os.getenv('NUM_FRAMES','124')),seed=int(os.getenv('SEED','42')),
            fps=24,audio_output=True,prompt=os.getenv('PROMPT','A dog falls asleep'),source_archive_sha256=os.environ['FL2VA_SOURCE_SHA256'])
if os.getenv('FL2VA_H3_IMAGE_SHA256'):
    report['h3_attention_code_sha256']=os.environ['FL2VA_H3_IMAGE_SHA256']
(pathlib.Path(os.environ['WORK'])/'validation-output/config.json').write_text(json.dumps(report,indent=2)+'\n')
print('GENERATION_CONFIG',json.dumps(report))
CONFIG_PY
python3 "$WORK/src/validation/prepare_native_evaluation.py" \
    "$WORK/validation-output/config.json" "$WORK/validation-output/runtime_identity.json" \
    "$WORK/src/validation/native_reference.json" "$PERSIST" \
    "$WORK/validation-output/evaluation_config_resolved.json" "${EVALUATION_CONFIG:-}"
say "单次 FL2VA：${HEIGHT}x${WIDTH} ${STEPS}步；生成后自动评测"
cat > "$WORK/run_and_measure.py" <<'MEASURE_PY'
"""Run the entry as an ordinary Python child. Never import torch or touch CUDA.

CLI: process_monitor.py OUTPUT_DIRECTORY ENTRY [ENTRY_ARGS...]
GPU allocator metrics are explicitly unavailable; model-provided timing remains
in the original stdout log. This monitor waits for actual child completion.
"""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import traceback


# Preflight and generation run in separate processes. The C++ launch adapter
# uses RTLD_NOLOAD, so the generation child must load the verified path too.
H3_CHILD = r'''
import ctypes
import os
from pathlib import Path
import runpy
import sys

sys.argv = sys.argv[1:]
sys.path[0] = str(Path(sys.argv[0]).resolve().parent)
import torch

hip_path = os.environ['FL2VA_H3_HIP_LIBRARY']
hip_library = ctypes.CDLL(hip_path)
print('H3_MHA_HIP_CHILD_READY', hip_path, flush=True)
runpy.run_path(sys.argv[0], run_name='__main__')
'''


def main():
    out=Path(sys.argv[1]);entry=sys.argv[2]
    out.mkdir(parents=True,exist_ok=True)
    command=[sys.executable,'-u',entry,*sys.argv[3:]]
    if os.getenv('FL2VA_H3_HIP_LIBRARY'):
        command=[sys.executable,'-u','-c',H3_CHILD,*command[2:]]
    (out/'generator-command.json').write_text(json.dumps(command,indent=2)+'\n')
    process=None;stop_signal=None;error=None;child_rc=None;rc=2

    def signal_child(signum):
        if process is not None:
            try:os.killpg(process.pid,signum)
            except ProcessLookupError:pass

    def interrupted(signum,_frame):
        nonlocal stop_signal
        if stop_signal is None:
            stop_signal=signum
            signal_child(signum)
            signal.alarm(5)
        else:
            signal_child(signal.SIGKILL)

    def stop_deadline(_signum,_frame):
        signal_child(signal.SIGKILL)

    signal.signal(signal.SIGTERM,interrupted)
    signal.signal(signal.SIGINT,interrupted)
    signal.signal(signal.SIGALRM,stop_deadline)
    start=time.monotonic()
    try:
        process=subprocess.Popen(command,start_new_session=True)
        if stop_signal is not None:
            signal_child(stop_signal)
        child_rc=process.wait()
        rc=128+stop_signal if stop_signal is not None else (child_rc if child_rc>=0 else 128-child_rc)
    except BaseException as exc:
        error=type(exc).__name__+': '+str(exc)
        traceback.print_exc()
        signal_child(signal.SIGKILL)
        if process is not None:
            child_rc=process.wait()
        rc=128+stop_signal if stop_signal is not None else 2
    finally:
        signal.alarm(0)
        elapsed=time.monotonic()-start
        rss=None;rss_error=None
        try:
            import resource
            rss=resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
            if sys.platform=='darwin':rss/=1024
        except Exception as exc:
            rss_error=type(exc).__name__+': '+str(exc)
        report=dict(status='INTERRUPTED' if stop_signal is not None else 'PASS' if rc==0 else 'FAIL',
            error=error,child_returncode=child_rc,monitor_exit_code=rc,
            generation_process_wall_seconds=elapsed,host_process_peak_rss_kib=rss,
            host_rss_scope='RUSAGE_CHILDREN.ru_maxrss: maximum among waited child processes, not aggregate tree memory',
            host_rss_error=rss_error,gpu=None,gpu_metrics_status='PENDING',
            resource_scope='External wall time and partial host RSS only. GPU memory not measured; no torch/CUDA calls in monitor.')
        try:
            (out/'process_metrics.json').write_text(json.dumps(report,indent=2)+'\n')
        except Exception:
            traceback.print_exc()
            if rc==0:rc=5
        print('GENERATION_PROCESS_EXIT',rc,'child_returncode='+str(child_rc),flush=True)
    return rc


if __name__=='__main__':
    raise SystemExit(main())
MEASURE_PY
if python3 -X faulthandler -u "$WORK/run_and_measure.py" "$WORK/validation-output" examples/minimax_h3.py fl2va --model-path="$SHARED" \
    --text="${PROMPT:-A dog falls asleep}" --first-frame="$FIRST_FRAME" \
    --num-frames="${NUM_FRAMES:-124}" --output="$WORK/validation-output/result.mp4" "${ARGS[@]}" \
    > "$WORK/validation-output/generation.log" 2>&1; then
    GENERATION_RC=0
else
    GENERATION_RC=$?
fi
cat "$WORK/validation-output/generation.log"
H3_GATE_RC=0
if [ -n "${FL2VA_H3_IMAGE_SHA256:-}" ]; then
    python3 "$SCRIPT_DIR/../tools/h3_attention_gate.py" "$WORK/validation-output" "$FL2VA_H3_IMAGE_SHA256" || H3_GATE_RC=$?
fi
export FIRST_FRAME
python3 - "$WORK/validation-output" "$GENERATION_RC" "$WORK/validation-output/evaluation_config_resolved.json" "$H3_GATE_RC" <<'EVALUATE_PY'
import hashlib,importlib.util,json,math,os,pathlib,re,sys
out=pathlib.Path(sys.argv[1]);generation_rc=int(sys.argv[2]);settings_path=pathlib.Path(sys.argv[3])
h3_gate_rc=int(sys.argv[4])
settings={};settings_error=None
try:
    if settings_path.exists():settings=json.loads(settings_path.read_text())
    elif os.getenv('EVALUATION_CONFIG'):raise ValueError('显式指定的评测配置不存在')
except Exception as exc:settings_error=str(exc)
config=json.loads((out/'config.json').read_text());process=json.loads((out/'process_metrics.json').read_text()) if (out/'process_metrics.json').exists() else {}
report=dict(schema=1,official_result='NOT_ISSUED',configuration=config,generation_exit=generation_rc,
            specifications={'status':'PENDING'},similarity={'status':'PENDING','reason':'缺少标准视频'},
            performance={'status':'PARTIAL','process':process},stability={'status':'PENDING','reason':'本次仅运行一次，未验证重复稳定性'},
            semantic_and_first_frame_official_review={'status':'PENDING','reason':'需要出题方评测标准'},
            engineering={'weight_percent':20,'status':'REVIEW_REQUIRED','reason':'九齿贡献、源码规范、复现及答辩由评审判断'},
            final_weights_percent={'specifications':20,'similarity':30,'performance_resources':30,'engineering':20},
            score=None,settings_error=settings_error,preflight=settings.get('preflight'),
            submission_readiness={'status':'NOT_CLEARED','reasons':[
                'VAE模型计算仍使用第三方路径，未取得适用许可或完成九齿实现',
                '编译九齿算子不能证明海光实际分派经过九齿，待调用证据']},
            reference_precision_difference='原版参考强制VAE BF16；候选保留Diffusers混合精度；本次比较包含此差异')
if settings_error:report['similarity']={'status':'ERROR','reason':settings_error}
def spec(path):
    import av
    with av.open(str(path)) as c:
        if len(c.streams.video)!=1:raise ValueError('必须恰有一个视频流')
        v=c.streams.video[0];codec=v.codec_context.name;rate=float(v.average_rate)
        shape=(v.height,v.width);frames=sum(1 for _ in c.decode(video=0))
    with av.open(str(path)) as c:
        if len(c.streams.audio)!=1:raise ValueError('必须恰有一个音频流')
        a=c.streams.audio[0];audio_codec=a.codec_context.name;hz=a.codec_context.sample_rate
        channels=a.codec_context.channels;samples=sum(f.samples for f in c.decode(audio=0))
    actual=dict(height=shape[0],width=shape[1],frames=frames,fps=rate,video_codec=codec,
                audio_codec=audio_codec,audio_channels=channels,audio_sample_rate=hz,audio_samples=samples)
    expected=dict(height=config['height'],width=config['width'],frames=config['frames'],fps=float(config['fps']),
                  video_codec='h264',audio_codec='aac',audio_channels=2,audio_sample_rate=32000)
    return dict(status='PASS' if samples>0 and all(actual[k]==v for k,v in expected.items()) else 'FAIL',actual=actual,expected=expected)
if generation_rc:
    report['specifications']={'status':'FAIL','reason':'生成进程失败'}
else:
    try:report['specifications']=spec(out/'result.mp4')
    except Exception as exc:report['specifications']={'status':'FAIL','reason':str(exc)}
(out/'specifications.json').write_text(json.dumps(report['specifications'],ensure_ascii=False,indent=2)+'\n')
keys=('first_frame_sha256','prompt','height','width','frames','steps','seed','fps','audio_output')
def same_generation(other):return all(k in other and other[k]==config[k] for k in keys)
reference=settings.get('reference_video')
if reference and report['specifications']['status']=='PASS' and not settings_error:
    try:
        reference=pathlib.Path(reference)
        if not reference.is_absolute():reference=settings_path.parent/reference
        if not reference.is_file():raise ValueError('标准视频不可读')
        reference_sha256=hashlib.sha256(reference.read_bytes()).hexdigest()
        expected_sha256=settings.get('reference_video_sha256')
        if expected_sha256 and reference_sha256!=expected_sha256:raise ValueError('参考视频SHA256不匹配')
        script=pathlib.Path(os.environ['WORK'])/'src/InfiniLM/examples/minimax_h3_compare.py'
        module_spec=importlib.util.spec_from_file_location('fl2va_existing_comparator',script)
        comparator=importlib.util.module_from_spec(module_spec);sys.modules[module_spec.name]=comparator;module_spec.loader.exec_module(comparator)
        comparison=comparator.compare_video_streams(reference,out/'result.mp4')
        threshold=settings.get('ssim_min_percent');matched=same_generation(settings.get('reference_config',{}))
        value=comparison['ssim_match_percent']
        status='PENDING';reason='缺少相同生成配置证明或相似度阈值'
        if threshold is not None:
            threshold=float(threshold)
            if not math.isfinite(threshold) or not 0<=threshold<=100:raise ValueError('SSIM阈值必须是0到100之间的有限数值')
        if not comparison['metadata_size_match'] or not comparison['decoded_length_match']:status='FAIL';reason='参考规格不一致'
        elif matched and threshold is not None and value is not None:
            status='PASS' if value>=threshold else 'FAIL';reason='按用户提供的配置与阈值检查，非官方判分'
        report['similarity']=dict(status=status,reason=reason,reference=str(reference),reference_sha256=reference_sha256,
                                  reference_hash_verified=bool(expected_sha256),reference_provenance=settings.get('reference_provenance'),reference_config_matches=matched,
                                  threshold_percent=threshold,metrics=comparison)
    except Exception as exc:report['similarity']={'status':'ERROR','reason':str(exc)}
timing={}
for key,value in re.findall(r'^\s+([a-z0-9_.]+)\s+([0-9]+(?:\.[0-9]+)?)\s+s(?:\s|$)',(out/'generation.log').read_text(errors='replace'),re.M):timing[key]=float(value)
report['performance']['example_timings_seconds']=timing
report['performance']['timing_scope']='example.total.end_to_end includes model setup, generation and encoding; excludes job dependency setup and evaluation'
report['performance']['baseline_comparison']={'status':'PENDING','reason':'缺少统一配置、资源和计时范围的Baseline'}
report['performance']['reference_single_run_observation']=settings.get('reference_context',{}).get('performance')
report['performance']['reference_comparability']='单次观测；非统一稳态Baseline，VAE精度路径有差异，不自动计算加速比'
baseline=settings.get('baseline',{})
if baseline and not settings_error:
    try:
        seconds=float(baseline['end_to_end_seconds']);actual=timing.get('total.end_to_end')
        if not math.isfinite(seconds) or seconds<=0:raise ValueError('Baseline耗时必须为有限正数')
        valid=same_generation(baseline.get('generation_config',{})) and baseline.get('gpu_count')==8 and baseline.get('timing_scope')=='example.total.end_to_end'
        if valid and actual and actual>0:
            report['performance']['baseline_comparison']=dict(status='MEASURED',baseline_seconds=seconds,candidate_seconds=actual,speedup=seconds/actual,score=None)
    except Exception as exc:report['performance']['baseline_comparison']={'status':'ERROR','reason':str(exc)}
statuses=[report['specifications']['status'],report['similarity']['status']]
if config.get('h3_attention_code_sha256'):
    h3_status='FAIL' if h3_gate_rc else 'PASS'
    report['h3_attention_runtime']={'status':h3_status,'exit_code':h3_gate_rc}
    statuses.append(h3_status)
gate='FAIL' if any(x in ('FAIL','ERROR') for x in statuses) else 'PASS' if all(x=='PASS' for x in statuses) else 'PENDING'
report['local_basic_gate']=gate
report['preliminary']=dict(local_basic_gate=gate,official_result='NOT_ISSUED',
    reproducibility='构建来源记录在build-selection.json及runtime_identity.json，干净重建仍需平台验收')
(out/'evaluation.json').write_text(json.dumps(report,ensure_ascii=False,indent=2)+'\n')
lines=['EVAL_SPECIFICATIONS '+json.dumps(report['specifications'],ensure_ascii=False),
       'EVAL_SIMILARITY '+json.dumps(report['similarity'],ensure_ascii=False),f'EVAL_LOCAL_BASIC_GATE {gate}',
       'EVAL_PERFORMANCE '+json.dumps(report['performance'],ensure_ascii=False),
       'EVAL_STABILITY PENDING：单次生成不能证明重复稳定性',
       'EVAL_ENGINEERING REVIEW_REQUIRED weight=20%',
       'EVAL_FINAL_SCORE PENDING：不自行计算官方分数',
       'EVAL_SUBMISSION_READINESS NOT_CLEARED',
       'EVAL_OFFICIAL_RESULT NOT_ISSUED']
(out/'evaluation.log').write_text('\n'.join(lines)+'\n');print('\n'.join(lines))
raise SystemExit(4 if gate=='FAIL' else 0)
EVALUATE_PY
say "FL2VA_SINGLE_RUN_DONE：评测信息已保存，待评测不等于通过"
