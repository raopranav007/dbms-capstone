// =====================================================================
// PROJECT 1 : Smart Campus Resource & Lab Booking System
// CO4 extension – MongoDB document store for maintenance reports and
// equipment metadata (semi-structured data that varies per equipment type).
//
// Run:   mongosh "mongodb://localhost:27017" nosql/mongo_maintenance_reports.js
// Atlas: mongosh "mongodb+srv://<cluster>.mongodb.net/" --username <user> nosql/mongo_maintenance_reports.js
//
// Why a document store here?
//  * A 3D-printer report carries nozzle temperature and filament data, a lab
//    report carries a list of 40 PCs with individual faults, a projector
//    report carries lamp hours. In SQL this needs many sparse columns or an
//    EAV table; in MongoDB each report is one self-describing document.
//  * Reports are written once and read as a whole (no cross-document
//    transactions), photos/attachment metadata are nested arrays.
//  * The CORE booking data stays relational because it needs multi-row ACID
//    transactions, overlap constraints and foreign keys.
// Link between both worlds: resource_code / maintenance_id (relational PK).
// =====================================================================

db = db.getSiblingDB("campus_booking");
db.maintenance_reports.drop();
db.equipment_metadata.drop();

// ------------------------------------------------------------------ JSON schema validation
db.createCollection("maintenance_reports", {
  validator: { $jsonSchema: {
    bsonType: "object",
    required: ["maintenance_id", "resource_code", "reported_at", "severity", "status"],
    properties: {
      maintenance_id: { bsonType: "int", description: "FK to PostgreSQL maintenance.maintenance_id" },
      resource_code:  { bsonType: "string" },
      severity:       { enum: ["LOW", "MEDIUM", "HIGH", "CRITICAL"] },
      status:         { enum: ["OPEN", "IN_PROGRESS", "CLOSED"] },
      cost_inr:       { bsonType: ["int", "double"], minimum: 0 }
    }
  }}
});

// ------------------------------------------------------------------ CREATE
db.maintenance_reports.insertMany([
  { maintenance_id: NumberInt(1), resource_code: "LAB-305", resource_type: "Computer Lab",
    reported_at: ISODate("2026-09-02T09:15:00Z"), severity: "HIGH", status: "CLOSED", cost_inr: 4800,
    technician: { name: "Dev Pillai", phone: "9876500011" },
    affected_systems: [ { pc: "305-PC07", fault: "SMPS failure", replaced: ["SMPS 450W"] },
                        { pc: "305-PC19", fault: "RAM error",    replaced: ["8GB DDR4"] } ],
    tags: ["hardware", "power"], downtime_hours: 6 },
  { maintenance_id: NumberInt(2), resource_code: "3DP-002", resource_type: "3D Printer",
    reported_at: ISODate("2026-11-29T09:00:00Z"), severity: "CRITICAL", status: "IN_PROGRESS", cost_inr: 0,
    printer: { nozzle_temp_c: 285, bed_temp_c: 60, filament: "PLA", error_code: "E0012" },
    photos: [ { file: "nozzle_1.jpg", size_kb: 512 }, { file: "nozzle_2.jpg", size_kb: 488 } ],
    tags: ["nozzle", "awaiting-spares"] },
  { maintenance_id: NumberInt(3), resource_code: "PRJ-004", resource_type: "Projector",
    reported_at: ISODate("2026-10-10T13:00:00Z"), severity: "MEDIUM", status: "CLOSED", cost_inr: 2500,
    lamp: { hours_used: 4120, rated_hours: 4000, replaced: true }, tags: ["lamp"] , downtime_hours: 4 },
  { maintenance_id: NumberInt(4), resource_code: "LAB-401", resource_type: "Computer Lab",
    reported_at: ISODate("2026-11-29T09:00:00Z"), severity: "CRITICAL", status: "IN_PROGRESS", cost_inr: 15000,
    affected_systems: [ { pc: "401-SW1", fault: "Core switch dead" } ], tags: ["network", "hardware"] },
  { maintenance_id: NumberInt(5), resource_code: "EQP-GPU1", resource_type: "Research Equipment",
    reported_at: ISODate("2026-08-21T08:00:00Z"), severity: "LOW", status: "CLOSED", cost_inr: 0,
    firmware: { from: "535.104", to: "550.54" }, tags: ["firmware"], downtime_hours: 4 },
  { maintenance_id: NumberInt(6), resource_code: "SH-01", resource_type: "Seminar Hall",
    reported_at: ISODate("2026-09-18T13:00:00Z"), severity: "MEDIUM", status: "CLOSED", cost_inr: 1200,
    hvac: { unit: "AC-2", gas_refilled: true }, tags: ["ac", "comfort"], downtime_hours: 24 }
]);

db.equipment_metadata.insertMany([
  { resource_code: "EQP-GPU1", vendor: "NVIDIA", model: "DGX Station A100", gpus: 4, vram_gb_each: 80,
    software: ["CUDA 12.4", "PyTorch 2.5", "TensorFlow 2.17"], warranty_until: ISODate("2028-03-31") },
  { resource_code: "3DP-001", vendor: "Creality", model: "K1", build_volume_mm: [220, 220, 250],
    materials: ["PLA", "PETG", "TPU"], max_speed_mm_s: 600 },
  { resource_code: "PRJ-001", vendor: "Epson", model: "EB-X51", lumens: 3600, inputs: ["HDMI", "HDMI", "VGA"] }
]);

// ------------------------------------------------------------------ READ
print("--- Open critical reports");
db.maintenance_reports.find({ severity: "CRITICAL", status: { $ne: "CLOSED" } },
                            { _id: 0, resource_code: 1, reported_at: 1, tags: 1 }).forEach(printjson);
print("--- Reports where a specific PC part was replaced (query inside an array of sub-documents)");
db.maintenance_reports.find({ "affected_systems.replaced": "SMPS 450W" }, { _id: 0, resource_code: 1, affected_systems: 1 }).forEach(printjson);
print("--- Equipment that supports PyTorch");
db.equipment_metadata.find({ software: /PyTorch/ }, { _id: 0, resource_code: 1, model: 1 }).forEach(printjson);

// ------------------------------------------------------------------ UPDATE
db.maintenance_reports.updateOne({ maintenance_id: 2 },
  { $set: { status: "CLOSED", closed_at: new Date(), cost_inr: 3200 }, $push: { tags: "nozzle-replaced" } });
db.equipment_metadata.updateMany({ vendor: "Epson" }, { $set: { last_serviced: new Date() } });

// ------------------------------------------------------------------ DELETE
db.equipment_metadata.deleteOne({ resource_code: "PRJ-001" });

// ------------------------------------------------------------------ INDEXES
db.maintenance_reports.createIndex({ resource_code: 1, reported_at: -1 });
db.maintenance_reports.createIndex({ tags: 1 });                 // multikey index on an array
db.maintenance_reports.createIndex({ maintenance_id: 1 }, { unique: true });

// ------------------------------------------------------------------ AGGREGATION PIPELINES
print("--- Cost and downtime by resource type");
db.maintenance_reports.aggregate([
  { $group: { _id: "$resource_type", reports: { $sum: 1 }, total_cost: { $sum: "$cost_inr" },
              avg_downtime_h: { $avg: "$downtime_hours" } } },
  { $sort: { total_cost: -1 } }
]).forEach(printjson);

print("--- Most frequent fault tags ($unwind + $group)");
db.maintenance_reports.aggregate([
  { $unwind: "$tags" },
  { $group: { _id: "$tags", count: { $sum: 1 } } },
  { $sort: { count: -1, _id: 1 } }, { $limit: 5 }
]).forEach(printjson);

print("--- Per-PC fault list for computer labs ($match → $unwind → $project)");
db.maintenance_reports.aggregate([
  { $match: { resource_type: "Computer Lab" } },
  { $unwind: "$affected_systems" },
  { $project: { _id: 0, lab: "$resource_code", pc: "$affected_systems.pc", fault: "$affected_systems.fault" } }
]).forEach(printjson);

print("--- $lookup: join reports with equipment metadata (document 'join')");
db.maintenance_reports.aggregate([
  { $lookup: { from: "equipment_metadata", localField: "resource_code", foreignField: "resource_code", as: "equipment" } },
  { $match: { "equipment.0": { $exists: true } } },
  { $project: { _id: 0, resource_code: 1, severity: 1, model: { $first: "$equipment.model" } } }
]).forEach(printjson);
