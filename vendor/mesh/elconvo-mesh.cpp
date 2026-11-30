// elconvo-mesh: the two 3D jobs Elconvo can't do in Swift.
//
//   elconvo-mesh step  <in.step> <out.stl> <fine|normal|draft>
//       Reads a STEP CAD file with OpenCASCADE, cuts its exact surfaces into triangles and writes a
//       binary STL in millimetres. The level sets how closely the triangles follow the curves.
//   elconvo-mesh draco <in.drc> <out.bin> <position-attribute-id>
//       Decodes one Draco-compressed glTF primitive. Writes: uint32 vertex count, float x,y,z per vertex,
//       uint32 triangle count, uint32 a,b,c per triangle (all little-endian).
//
// Errors go to stderr as one plain sentence, exit code 1.
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>

#include <BRepBndLib.hxx>
#include <BRepMesh_IncrementalMesh.hxx>
#include <BRep_Tool.hxx>
#include <Bnd_Box.hxx>
#include <IFSelect_ReturnStatus.hxx>
#include <Interface_Static.hxx>
#include <Message.hxx>
#include <Message_Messenger.hxx>
#include <Poly_Triangulation.hxx>
#include <STEPControl_Reader.hxx>
#include <TopExp_Explorer.hxx>
#include <TopoDS.hxx>
#include <TopoDS_Face.hxx>
#include <TopoDS_Shape.hxx>

#include "draco/compression/decode.h"

static int fail(const std::string &why) {
    std::fprintf(stderr, "%s\n", why.c_str());
    return 1;
}

static void put32(std::ofstream &o, uint32_t v) { o.write(reinterpret_cast<const char *>(&v), 4); }
static void putf(std::ofstream &o, float v) { o.write(reinterpret_cast<const char *>(&v), 4); }

static int step(const char *in, const char *out, const std::string &level) {
    STEPControl_Reader reader;
    Interface_Static::SetCVal("xstep.cascade.unit", "MM");   // STL is read as millimetres by every slicer
    if (reader.ReadFile(in) != IFSelect_RetDone) return fail("This isn't a STEP file Elconvo can read.");
    if (reader.TransferRoots() == 0) return fail("This STEP file has no solid shapes in it.");
    TopoDS_Shape shape = reader.OneShape();
    if (shape.IsNull()) return fail("This STEP file has no solid shapes in it.");

    Bnd_Box box;
    BRepBndLib::Add(shape, box);
    if (box.IsVoid()) return fail("This STEP file has no solid shapes in it.");
    double x0, y0, z0, x1, y1, z1;
    box.Get(x0, y0, z0, x1, y1, z1);
    double size = std::sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0) + (z1 - z0) * (z1 - z0));
    // How far a triangle may stray from the true surface, relative to the part's size, never finer than
    // a micron or coarser than 0.5 mm; plus the largest angle one triangle may cover on a curve.
    double share = level == "fine" ? 0.0002 : level == "draft" ? 0.003 : 0.0008;
    double angle = level == "fine" ? 0.2 : level == "draft" ? 0.6 : 0.35;
    double deflection = std::fmin(std::fmax(size * share, 0.001), 0.5);
    BRepMesh_IncrementalMesh mesher(shape, deflection, Standard_False, angle, Standard_True);

    std::vector<float> tris;
    for (TopExp_Explorer ex(shape, TopAbs_FACE); ex.More(); ex.Next()) {
        const TopoDS_Face &face = TopoDS::Face(ex.Current());
        TopLoc_Location loc;
        Handle(Poly_Triangulation) t = BRep_Tool::Triangulation(face, loc);
        if (t.IsNull()) continue;
        gp_Trsf where = loc.Transformation();
        bool flip = face.Orientation() == TopAbs_REVERSED;
        for (int i = 1; i <= t->NbTriangles(); ++i) {
            int a, b, c;
            t->Triangle(i).Get(a, b, c);
            if (flip) std::swap(b, c);
            for (int n : {a, b, c}) {
                gp_Pnt p = t->Node(n).Transformed(where);
                tris.push_back(float(p.X()));
                tris.push_back(float(p.Y()));
                tris.push_back(float(p.Z()));
            }
        }
    }
    if (tris.empty()) return fail("Couldn't turn this STEP file's surfaces into triangles.");

    std::ofstream o(out, std::ios::binary);
    if (!o) return fail("Couldn't write the converted model.");
    char header[80] = "Elconvo from STEP (millimetres)";
    o.write(header, 80);
    uint32_t count = uint32_t(tris.size() / 9);
    put32(o, count);
    for (size_t i = 0; i < tris.size(); i += 9) {
        // Facet normal from the winding; slicers recompute it, but some viewers use it.
        float ux = tris[i + 3] - tris[i], uy = tris[i + 4] - tris[i + 1], uz = tris[i + 5] - tris[i + 2];
        float vx = tris[i + 6] - tris[i], vy = tris[i + 7] - tris[i + 1], vz = tris[i + 8] - tris[i + 2];
        float nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
        float len = std::sqrt(nx * nx + ny * ny + nz * nz);
        if (len > 0) { nx /= len; ny /= len; nz /= len; }
        putf(o, nx); putf(o, ny); putf(o, nz);
        for (int k = 0; k < 9; ++k) putf(o, tris[i + k]);
        o.write("\0\0", 2);
    }
    return o.good() ? 0 : fail("Couldn't write the converted model.");
}

static int dracoDecode(const char *in, const char *out, int positionID) {
    std::ifstream f(in, std::ios::binary);
    std::vector<char> data((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    draco::DecoderBuffer buffer;
    buffer.Init(data.data(), data.size());
    draco::Decoder decoder;
    auto decoded = decoder.DecodeMeshFromBuffer(&buffer);
    if (!decoded.ok()) return fail("Couldn't unpack this model's Draco compression.");
    std::unique_ptr<draco::Mesh> mesh = std::move(decoded).value();
    const draco::PointAttribute *pos = positionID >= 0 ? mesh->GetAttributeByUniqueId(positionID) : nullptr;
    if (!pos) pos = mesh->GetNamedAttribute(draco::GeometryAttribute::POSITION);
    if (!pos) return fail("This compressed model has no vertex positions.");

    std::ofstream o(out, std::ios::binary);
    if (!o) return fail("Couldn't write the unpacked model.");
    put32(o, mesh->num_points());
    float p[3] = {0, 0, 0};
    for (draco::PointIndex i(0); i < mesh->num_points(); ++i) {
        pos->ConvertValue<float, 3>(pos->mapped_index(i), p);
        putf(o, p[0]); putf(o, p[1]); putf(o, p[2]);
    }
    put32(o, mesh->num_faces());
    for (draco::FaceIndex i(0); i < mesh->num_faces(); ++i) {
        const auto &face = mesh->face(i);
        for (int k = 0; k < 3; ++k) put32(o, face[k].value());
    }
    return o.good() ? 0 : fail("Couldn't write the unpacked model.");
}

int main(int argc, char **argv) {
    Message::DefaultMessenger()->ChangePrinters().Clear();   // OpenCASCADE's own chatter; errors are ours
    std::string mode = argc > 1 ? argv[1] : "";
    if (mode == "step" && argc >= 4) return step(argv[2], argv[3], argc > 4 ? argv[4] : "normal");
    if (mode == "draco" && argc >= 4) return dracoDecode(argv[2], argv[3], argc > 4 ? std::atoi(argv[4]) : -1);
    std::fprintf(stderr, "usage: elconvo-mesh step <in.step> <out.stl> [fine|normal|draft]\n"
                         "       elconvo-mesh draco <in.drc> <out.bin> [position-attribute-id]\n");
    return 2;
}
