const SOLVED_MATPOWER = joinpath(@__DIR__, "fixtures", "matpower_solved_antiparallel.m")
const PV_SETPOINTS_MATPOWER = joinpath(@__DIR__, "fixtures", "matpower_pv_setpoints.m")

_dataset(rec, entry, type) = PFP.get_datasets(rec)[(entry, type)]
_by_id(ds) = Dict(zip(ds.ids, ds.values))
_doc_ids(sys, type) = Set(PFP.get_value(c, :id) for c in PFP.get_components(sys, type))

@testset "Recording: solved Matpower case" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(SOLVED_MATPOWER))
    @test PFP.get_source_type(rec) == "matpower"
    for (entry, field) in
        (("PowerFlowVoltageMagnitude", :magnitude), ("PowerFlowVoltageAngle", :angle))
        ds = _dataset(rec, entry, "ACBus")
        @test Set(ds.ids) == _doc_ids(sys, "ACBus")
        for bus in PFP.get_components(sys, "ACBus")
            @test _by_id(ds)[PFP.get_value(bus, :id)] == PFP.get_value(bus, field)
        end
    end
    bus2 = only(
        b for b in PFP.get_components(sys, "ACBus") if PFP.get_value(b, :number) == 2
    )
    bus2_id = PFP.get_value(bus2, :id)
    @test _by_id(_dataset(rec, "PowerFlowVoltageAngle", "ACBus"))[bus2_id] ≈ deg2rad(-2.5)
    @test _by_id(_dataset(rec, "PowerFlowVoltageMagnitude", "ACBus"))[bus2_id] ≈ 0.995
    # Rows 2→3 (MW/MVAr 20.1, 5.3, -20.0, -5.0 on 50 MVA) and the out-of-service 1→3
    # (zeros) join buses of different voltage, so both are transformers. Values are keyed
    # by each TwoWindingTransformer's id, not its circuit's.
    xfmr_id = Dict(
        PFP.get_value(c, :name) => PFP.get_value(c, :id) for
        c in PFP.get_components(sys, "TwoWindingTransformer")
    )
    for (entry, mw) in (
        ("PowerFlowBranchActivePowerFromTo", 20.1),
        ("PowerFlowBranchReactivePowerFromTo", 5.3),
        ("PowerFlowBranchActivePowerToFrom", -20.0),
        ("PowerFlowBranchReactivePowerToFrom", -5.0),
    )
        ds = _dataset(rec, entry, "TwoWindingTransformer")
        @test Set(ds.ids) == Set(values(xfmr_id))
        @test _by_id(ds)[xfmr_id["bus-2-bus-3-i_3"]] ≈ mw / 50.0
        @test _by_id(ds)[xfmr_id["bus-1-bus-3-i_4"]] == 0.0
    end
    # Every Line's FromTo values equal the document's flows at its from end.
    active = _dataset(rec, "PowerFlowBranchActivePowerFromTo", "Line")
    reactive = _dataset(rec, "PowerFlowBranchReactivePowerFromTo", "Line")
    @test Set(active.ids) == _doc_ids(sys, "Line")
    for line in PFP.get_components(sys, "Line")
        id = PFP.get_value(line, :id)
        @test _by_id(active)[id] * 50.0 ≈ PFP.get_value(line, :active_power_flow)
        @test _by_id(reactive)[id] * 50.0 ≈ PFP.get_value(line, :reactive_power_flow)
    end
end

@testset "Recording: Matpower case without solved columns" begin
    pm = PFP.PowerModelsData(joinpath(MATPOWER_DIR, "case5.m"))
    (_, rec) = PFP._build_power_flow_case(pm)
    @test Set(keys(PFP.get_datasets(rec))) ==
          Set([("PowerFlowVoltageMagnitude", "ACBus"), ("PowerFlowVoltageAngle", "ACBus")])
end

@testset "Recording: PSS/E star bus and unavailable bus" begin
    pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "case6_3w.raw"))
    (sys, rec) = PFP._build_power_flow_case(pm)
    @test PFP.get_source_type(rec) == "pti"
    @test Set(keys(PFP.get_datasets(rec))) ==
          Set([("PowerFlowVoltageMagnitude", "ACBus"), ("PowerFlowVoltageAngle", "ACBus")])
    star =
        PFP.get_value(only(PFP.get_components(sys, "ThreeWindingTransformer")), :star_bus)
    @test star in _dataset(rec, "PowerFlowVoltageAngle", "ACBus").ids

    pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "case7_tplgy.raw"))
    (sys, rec) = PFP._build_power_flow_case(pm)
    # The file's isolated bus (IDE = 4) is built as an unavailable bus.
    unavailable = only(
        b for b in PFP.get_components(sys, "ACBus") if !PFP.get_value(b, :available)
    )
    @test PFP.get_value(unavailable, :id) in
          _dataset(rec, "PowerFlowVoltageAngle", "ACBus").ids
end

@testset "Recording: power_units does not change the recorded values" begin
    pm = PFP.PowerModelsData(SOLVED_MATPOWER)
    (_, natural) = PFP._build_power_flow_case(pm)
    (_, component) = PFP._build_power_flow_case(pm; power_units = "COMPONENT_BASE")
    @test keys(PFP.get_datasets(natural)) == keys(PFP.get_datasets(component))
    for (key, ds) in PFP.get_datasets(natural)
        other = _dataset(component, key...)
        @test (ds.ids, ds.names, ds.values) == (other.ids, other.names, other.values)
    end
end

@testset "Recording: build_openapi_system builds the same document" begin
    pm = PFP.PowerModelsData(SOLVED_MATPOWER)
    mktempdir() do dir
        a = PFP.to_json(PFP.build_openapi_system(pm), joinpath(dir, "a.json"))
        b = PFP.to_json(first(PFP._build_power_flow_case(pm)), joinpath(dir, "b.json"))
        @test read(a, String) == read(b, String)
    end
end

@testset "Recording: an unknown entry type throws" begin
    rec = PFP.RecordedOutputs("matpower")
    @test_throws r"NotADataset" PFP.record_output!(
        rec,
        "NotADataset",
        "ACBus",
        1,
        "b1",
        1.0,
    )
end

_reader(dir) =
    IS.open_outputs_reader(dir; check = PowerOutputSchemas.check_power_convention)
_read(reader, entry, type) =
    IS.read_dataset(Float64, reader, "model", PFP._dataset_name(entry, type))[1]
_axis(reader, type) = IS.read_axis_data(reader, "model", type)

# The fixture has three buses, two Lines (1-2 and 2-1) and two TwoWindingTransformers
# (2-3 and 1-3, joining buses of different voltage).
const SOLVED_MATPOWER_DATASETS = Set([
    "PowerFlowVoltageMagnitude__ACBus",
    "PowerFlowVoltageAngle__ACBus",
    "PowerFlowBranchActivePowerFromTo__Line",
    "PowerFlowBranchActivePowerToFrom__Line",
    "PowerFlowBranchReactivePowerFromTo__Line",
    "PowerFlowBranchReactivePowerToFrom__Line",
    "PowerFlowBranchActivePowerFromTo__TwoWindingTransformer",
    "PowerFlowBranchActivePowerToFrom__TwoWindingTransformer",
    "PowerFlowBranchReactivePowerFromTo__TwoWindingTransformer",
    "PowerFlowBranchReactivePowerToFrom__TwoWindingTransformer",
])

@testset "Dataset name joins entry and component type" begin
    @test PFP._dataset_name("PowerFlowVoltageAngle", "ACBus") ==
          "PowerFlowVoltageAngle__ACBus"
end

@testset "Artifact: solved Matpower case" begin
    dir = joinpath(mktempdir(), "nested", "case")
    system = PFP.write_power_flow_case(dir, SOLVED_MATPOWER)
    (_, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(SOLVED_MATPOWER))
    reader = _reader(dir)
    doc = IS.get_document(reader)
    model = only(IS.get_models(doc))
    @test IS.get_model_type(model) == "power_flow"
    @test IS.get_settings(model) == Dict{String, Any}(
        "base_power" => 50.0,
        "network_resolution" => "nodal",
        "time_step_count" => 1,
        "source_type" => "matpower",
    )
    uuid = IS.get_source_data_uuid(model)
    @test IS.get_systems(doc) == Dict(uuid => "system-$(uuid)")
    bundle_json = joinpath(dir, "system-$(uuid)", "system.json")
    expected_json = PFP.to_json(system, joinpath(mktempdir(), "s.json"))
    @test read(bundle_json, String) == read(expected_json, String)
    @test Set(IS.list_datasets(reader, "model")) == SOLVED_MATPOWER_DATASETS
    for ((entry, type), ds) in PFP.get_datasets(rec)
        axis = _axis(reader, type)
        @test vec(IS.get_ids(axis)) == ds.ids
        @test vec(IS.get_labels(axis)) == ds.names
        @test _read(reader, entry, type) == reshape(ds.values, :, 1)
    end
    @test Set(vec(IS.get_ids(_axis(reader, "Line")))) == _doc_ids(system, "Line")
    @test Set(vec(IS.get_ids(_axis(reader, "TwoWindingTransformer")))) ==
          _doc_ids(system, "TwoWindingTransformer")
end

@testset "Artifact: dataset identity" begin
    dir = mktempdir()
    PFP.write_power_flow_case(dir, SOLVED_MATPOWER)
    reader = _reader(dir)
    model = only(IS.get_models(IS.get_document(reader)))
    datasets = IS.get_datasets(model)
    @test Set(IS.get_name.(datasets)) == SOLVED_MATPOWER_DATASETS
    @test length(unique(IS.get_name.(datasets))) == length(datasets)
    for d in datasets
        type = split(IS.get_name(d), "__")[2]
        @test startswith(IS.get_name(d), IS.get_entry_type(d) * "__")
        @test isempty(IS.get_qualifiers(d))
        @test isempty(IS.get_annotations(d))
        @test IS.component_column_types(model, d) == [[type]]
    end
    branch_signatures = [
        IS.axis_signature(model, d) for d in datasets if
        IS.get_entry_type(d) == "PowerFlowBranchActivePowerFromTo"
    ]
    @test length(unique(branch_signatures)) == length(branch_signatures) == 2
end

@testset "Artifact: power convention accepts a power_flow model" begin
    dir = mktempdir()
    PFP.write_power_flow_case(dir, SOLVED_MATPOWER)
    reader = IS.open_outputs_reader(dir; check = PowerOutputSchemas.check_power_convention)
    @test IS.get_model_type(only(IS.get_models(IS.get_document(reader)))) == "power_flow"
end

@testset "Artifact: the producer is PowerFlowFileParser" begin
    for path in (SOLVED_MATPOWER, joinpath(PSSE_RAW_DIR, "case6_3w.raw"))
        dir = mktempdir()
        PFP.write_power_flow_case(dir, path)
        doc = IS.get_document(_reader(dir))
        @test IS.get_package(IS.get_producer(doc)) == "PowerFlowFileParser"
    end
end

@testset "Artifact: cases without branch flows have voltages only" begin
    for (path, source_type) in (
        (joinpath(PSSE_RAW_DIR, "case6_3w.raw"), "pti"),
        (joinpath(MATPOWER_DIR, "case5.m"), "matpower"),
    )
        dir = mktempdir()
        system = PFP.write_power_flow_case(dir, path)
        reader = _reader(dir)
        model = only(IS.get_models(IS.get_document(reader)))
        @test IS.get_settings(model)["source_type"] == source_type
        @test length(IS.list_datasets(reader, "model")) == 2
        @test Set(vec(IS.get_ids(_axis(reader, "ACBus")))) == _doc_ids(system, "ACBus")
        uuid = IS.get_source_data_uuid(model)
        @test isfile(joinpath(dir, "system-$(uuid)", "system.json"))
    end
end

@testset "Artifact: bus names from a formatter label the axis" begin
    dir = mktempdir()
    PFP.write_power_flow_case(
        dir,
        PFP.PowerModelsData(SOLVED_MATPOWER);
        bus_name_formatter = d -> "B$(d["bus_i"])",
    )
    @test sort(vec(IS.get_labels(_axis(_reader(dir), "ACBus")))) == ["B1", "B2", "B3"]
end

@testset "Artifact: a partially recorded component type throws before writing" begin
    (sys, full) = PFP._build_power_flow_case(PFP.PowerModelsData(SOLVED_MATPOWER))
    partial = PFP.RecordedOutputs("matpower")
    ds = PFP.get_datasets(full)[("PowerFlowVoltageAngle", "ACBus")]
    for i in 2:length(ds.ids)
        PFP.record_output!(
            partial, "PowerFlowVoltageAngle", "ACBus", ds.ids[i], ds.names[i], ds.values[i],
        )
    end
    dir = mktempdir()
    message = "PowerFlowVoltageAngle on ACBus has no value for ACBus \"$(ds.names[1])\""
    @test_throws Regex(message) PFP._write_artifact(dir, sys, partial)
    @test !isfile(joinpath(dir, "outputs.json"))
end

@testset "Artifact: an existing artifact is not overwritten" begin
    dir = mktempdir()
    PFP.write_power_flow_case(dir, SOLVED_MATPOWER)
    before = read(joinpath(dir, "outputs.json"), String)
    @test_throws ArgumentError PFP.write_power_flow_case(dir, SOLVED_MATPOWER)
    @test read(joinpath(dir, "outputs.json"), String) == before
end

@testset "A Matpower PV or REF bus keeps the file's VM and holds VG as its setpoint" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(PV_SETPOINTS_MATPOWER))
    buses = Dict(PFP.get_value(b, :number) => b for b in PFP.get_components(sys, "ACBus"))
    @test PFP.get_value(buses[1], :magnitude) == 1.02
    @test PFP.get_value(buses[1], :voltage_setpoint) == 1.05
    # The only generator at bus 2 is out of service, so nothing regulates the bus.
    @test PFP.get_value(buses[2], :magnitude) == 0.97
    @test isnothing(PFP.get_value(buses[2], :voltage_setpoint))
    magnitudes = _by_id(_dataset(rec, "PowerFlowVoltageMagnitude", "ACBus"))
    @test magnitudes[PFP.get_value(buses[1], :id)] == 1.02
    @test magnitudes[PFP.get_value(buses[2], :id)] == 0.97
end

@testset "Artifact: data that is not in per unit throws before writing" begin
    pm = PFP.PowerModelsData(SOLVED_MATPOWER; pm_data_corrections = false)
    dir = mktempdir()
    @test_throws r"not in per unit" PFP.write_power_flow_case(dir, pm)
    @test !isfile(joinpath(dir, "outputs.json"))
end
