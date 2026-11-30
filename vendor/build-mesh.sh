#!/bin/zsh
# Builds vendor/bin/elconvo-mesh, the helper behind STEP → STL and Draco-compressed GLB:
#   OpenCASCADE 8.0.1 (LGPL 2.1 + exception), only the toolkits that read STEP and mesh it, with the
#   BRepMesh cone-seam fix Elslicer carries (mesh/0001-*.patch).
#   Draco 1.5.7 (Apache 2.0), decoder only.
# Universal (Apple Silicon + Intel), static, macOS 14+. Takes a while the first time; nothing is installed
# anywhere else. Output: vendor/bin/elconvo-mesh and its licences in vendor/licenses/.
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$PWD
SRC=$ROOT/src
OUT=$ROOT/build/mesh
JOBS=$(sysctl -n hw.ncpu)
OCCT=8_0_1 DRACO=1.5.7
mkdir -p "$SRC" "$OUT" "$ROOT/bin" "$ROOT/licenses"
ARCHS="arm64;x86_64"

if [[ ! -d "$SRC/OCCT-$OCCT" ]]; then
    echo "· downloading OpenCASCADE $OCCT"
    curl -fsSL "https://github.com/Open-Cascade-SAS/OCCT/archive/refs/tags/V$OCCT.tar.gz" -o "$SRC/occt.tar.gz"
    tar -xf "$SRC/occt.tar.gz" -C "$SRC" && rm "$SRC/occt.tar.gz"
    (cd "$SRC/OCCT-$OCCT" && patch -p1 --quiet < "$ROOT/mesh/0001-BRepMesh-seam-pcurve-at-edge-parameter.patch")
fi
if [[ ! -d "$SRC/draco-$DRACO" ]]; then
    echo "· downloading Draco $DRACO"
    curl -fsSL "https://github.com/google/draco/archive/refs/tags/$DRACO.tar.gz" -o "$SRC/draco.tar.gz"
    tar -xf "$SRC/draco.tar.gz" -C "$SRC" && rm "$SRC/draco.tar.gz"
fi

COMMON=(-DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES="$ARCHS" -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0
        -DCMAKE_CXX_STANDARD=17)

if [[ ! -f "$OUT/.done-occt" ]]; then
    echo "· OpenCASCADE (universal)"
    cmake -S "$SRC/OCCT-$OCCT" -B "$OUT/occt-build" "${COMMON[@]}" -DCMAKE_INSTALL_PREFIX="$OUT/occt" \
        -DBUILD_LIBRARY_TYPE=Static -DINSTALL_DIR_LAYOUT=Unix -DINSTALL_DIR_LIB=lib -DINSTALL_DIR_INCLUDE=include \
        -DUSE_TK=OFF -DUSE_TBB=OFF -DUSE_FREETYPE=OFF -DUSE_FFMPEG=OFF -DUSE_VTK=OFF -DUSE_OPENGL=OFF -DUSE_GLES2=OFF \
        -DUSE_FREEIMAGE=OFF -DUSE_RAPIDJSON=OFF -DUSE_DRACO=OFF -DUSE_TCL=OFF -DUSE_XLIB=OFF \
        -DBUILD_DOC_Overview=OFF -DBUILD_SAMPLES_QT=OFF -DBUILD_Inspector=OFF \
        -DBUILD_MODULE_ApplicationFramework=OFF -DBUILD_MODULE_Draw=OFF -DBUILD_MODULE_Visualization=OFF \
        -DBUILD_MODULE_FoundationClasses=ON -DBUILD_MODULE_ModelingData=ON -DBUILD_MODULE_ModelingAlgorithms=ON \
        -DBUILD_MODULE_DataExchange=ON >/dev/null
    cmake --build "$OUT/occt-build" -j$JOBS >/dev/null
    cmake --install "$OUT/occt-build" >/dev/null
    touch "$OUT/.done-occt"
fi

if [[ ! -f "$OUT/.done-draco" ]]; then
    echo "· Draco (universal)"
    cmake -S "$SRC/draco-$DRACO" -B "$OUT/draco-build" "${COMMON[@]}" -DCMAKE_INSTALL_PREFIX="$OUT/draco" \
        -DBUILD_SHARED_LIBS=OFF -DDRACO_TRANSCODER_SUPPORTED=OFF -DDRACO_JS_GLUE=OFF -DDRACO_TESTS=OFF >/dev/null
    cmake --build "$OUT/draco-build" -j$JOBS --target draco_static >/dev/null
    cmake --install "$OUT/draco-build" >/dev/null 2>&1 || true
    touch "$OUT/.done-draco"
fi

echo "· elconvo-mesh"
DRACO_LIB=$(find "$OUT/draco" "$OUT/draco-build" -name libdraco.a | head -1)
DRACO_INC=("-I$SRC/draco-$DRACO/src" "-I$OUT/draco-build")
LIBS=()
for l in TKDESTEP TKDE TKXSBase TKShHealing TKMesh TKBool TKBO TKPrim TKTopAlgo TKGeomAlgo TKBRep TKGeomBase \
         TKG3d TKG2d TKMath TKernel TKXCAF TKLCAF TKCAF TKCDF TKVCAF TKV3d TKService TKHLR; do
    [[ -f "$OUT/occt/lib/lib$l.a" ]] && LIBS+=("$OUT/occt/lib/lib$l.a")
done
clang++ -std=c++17 -O2 -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
    -I"$OUT/occt/include" -I"$OUT/occt/include/opencascade" "${DRACO_INC[@]}" \
    mesh/elconvo-mesh.cpp "${LIBS[@]}" "$DRACO_LIB" -framework Foundation -o bin/elconvo-mesh
strip -x bin/elconvo-mesh

cp "$SRC/OCCT-$OCCT/LICENSE_LGPL_21.txt" licenses/opencascade-LGPL-2.1.txt
cp "$SRC/OCCT-$OCCT/OCCT_LGPL_EXCEPTION.txt" licenses/opencascade-LGPL-exception.txt
cp "$SRC/draco-$DRACO/LICENSE" licenses/draco-Apache-2.0.txt
echo "Built vendor/bin/elconvo-mesh ($(du -h bin/elconvo-mesh | cut -f1))"
