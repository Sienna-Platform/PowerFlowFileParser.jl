const SOLVED_MATPOWER = joinpath(@__DIR__, "fixtures", "matpower_solved_antiparallel.m")
const PV_SETPOINTS_MATPOWER = joinpath(@__DIR__, "fixtures", "matpower_pv_setpoints.m")

_dataset(rec, entry, type) = PFP.get_datasets(rec)[(entry, type)]
_by_id(ds) = Dict(zip(ds.ids, ds.values))
_doc_ids(sys, type) = Set(PFP.get_value(c, :id) for c in PFP.get_components(sys, type))

@testset "Recording: solved Matpower case" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(SOLVED_MATPOWER))
    @test PFP.get_source_type(rec) == "matpower"
    for entry in ("PowerFlowVoltageMagnitude", "PowerFlowVoltageAngle")
        @test Set(_dataset(rec, entry, "ACBus").ids) == _doc_ids(sys, "ACBus")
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
    @test Set(_dataset(rec, "PowerFlowBranchActivePowerFromTo", "Line").ids) ==
          _doc_ids(sys, "Line")
    @test Set(_dataset(rec, "PowerFlowBranchReactivePowerFromTo", "Line").ids) ==
          _doc_ids(sys, "Line")
end

@testset "Recording: Matpower case without solved columns" begin
    pm = PFP.PowerModelsData(joinpath(MATPOWER_DIR, "case5.m"))
    (_, rec) = PFP._build_power_flow_case(pm)
    @test Set(keys(PFP.get_datasets(rec))) == Set([
        ("PowerFlowVoltageMagnitude", "ACBus"), ("PowerFlowVoltageAngle", "ACBus"),
        ("PowerFlowGeneratorReactivePower", "ThermalStandard"),
        ("PowerFlowGeneratorActivePower", "ThermalStandard"),
    ])
end

@testset "Recording: PSS/E star bus and unavailable bus" begin
    pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "case6_3w.raw"))
    (sys, rec) = PFP._build_power_flow_case(pm)
    @test PFP.get_source_type(rec) == "pti"
    @test Set(entry for (entry, type) in keys(PFP.get_datasets(rec)) if type == "ACBus") ==
          Set(["PowerFlowVoltageMagnitude", "PowerFlowVoltageAngle"])
    @test !any(
        startswith(entry, "PowerFlowBranch") for (entry, _) in keys(PFP.get_datasets(rec))
    )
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

_axis_suffix(entry) = isempty(PFP._axis_subset(entry)) ? "" : "__" * PFP._axis_subset(entry)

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
    "PowerFlowGeneratorActivePower__ThermalStandard",
    "PowerFlowGeneratorReactivePower__ThermalStandard",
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
        axis = _axis(reader, type * _axis_suffix(entry))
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
        datasets = IS.list_datasets(reader, "model")
        @test !any(startswith("PowerFlowBranch"), datasets)
        @test length(datasets) == 4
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
    @test PFP.get_value(buses[1], :voltage_setpoint) == 1.05
    # The only generator at bus 2 is out of service, so nothing regulates the bus.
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

const GENERATORS_MATPOWER = joinpath(@__DIR__, "fixtures", "matpower_generators.m")

# Generator id by the number of its bus.
function _gen_ids_by_bus(sys)
    bus_number = Dict(
        PFP.get_value(b, :id) => PFP.get_value(b, :number) for
        b in PFP.get_components(sys, "ACBus")
    )
    return Dict(
        bus_number[PFP.get_value(g, :bus)] => PFP.get_value(g, :id) for
        g in PFP.get_components(sys, "ThermalStandard")
    )
end

_gen_component(sys, type, id) =
    only(g for g in PFP.get_components(sys, type) if PFP.get_value(g, :id) == id)

@testset "Generators: every in-service machine has a P row and a Q row" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(GENERATORS_MATPOWER))
    ids = _gen_ids_by_bus(sys)
    q = _dataset(rec, "PowerFlowGeneratorReactivePower", "ThermalStandard")
    p = _dataset(rec, "PowerFlowGeneratorActivePower", "ThermalStandard")
    @test q.ids == [ids[1], ids[2], ids[3]]
    @test p.ids == q.ids
    @test p.names == q.names
    # PG and QG in MW and MVAr over the 50 MVA base.
    @test p.values ≈ [60.5, 30.0, 10.0] ./ 50.0
    @test q.values ≈ [16.0, 5.0, 2.0] ./ 50.0
end

@testset "Generators: an out-of-service machine has no row" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(GENERATORS_MATPOWER))
    ids = _gen_ids_by_bus(sys)
    @test !PFP.get_value(_gen_component(sys, "ThermalStandard", ids[4]), :available)
    for entry in ("PowerFlowGeneratorReactivePower", "PowerFlowGeneratorActivePower")
        @test !(ids[4] in _dataset(rec, entry, "ThermalStandard").ids)
    end
end

@testset "Generators: a machine at a PQ bus has rows" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(GENERATORS_MATPOWER))
    ids = _gen_ids_by_bus(sys)
    q = _by_id(_dataset(rec, "PowerFlowGeneratorReactivePower", "ThermalStandard"))
    p = _by_id(_dataset(rec, "PowerFlowGeneratorActivePower", "ThermalStandard"))
    @test q[ids[3]] ≈ 2.0 / 50.0
    @test p[ids[3]] ≈ 10.0 / 50.0
    pq_gen = _gen_component(sys, "ThermalStandard", ids[3])
    @test PFP.get_value(pq_gen, :reactive_power_setpoint) ≈ 2.0
end

@testset "Generators: a remote-regulating machine's Q row is its QG and no warning is logged" begin
    pm = PFP.PowerModelsData(GENERATORS_MATPOWER)
    pm.data["gen"][2]["regulated_bus_number"] = 3
    logs, (sys, rec) = Test.collect_test_logs(; min_level = Logging.Warn) do
        PFP._build_power_flow_case(pm)
    end
    @test isempty(logs)
    ids = _gen_ids_by_bus(sys)
    q = _by_id(_dataset(rec, "PowerFlowGeneratorReactivePower", "ThermalStandard"))
    @test q[ids[2]] ≈ 5.0 / 50.0
end

@testset "Generators: a machine without a Q range has rows" begin
    # Equal limits, then reversed limits, on the generator at bus 2 (per unit on 50 MVA).
    for (qmin, qmax) in ((0.1, 0.1), (0.2, -0.2))
        pm = PFP.PowerModelsData(GENERATORS_MATPOWER)
        pm.data["gen"][2]["qmin"] = qmin
        pm.data["gen"][2]["qmax"] = qmax
        dir = mktempdir()
        sys = PFP.write_power_flow_case(dir, pm)
        ids = _gen_ids_by_bus(sys)
        setpoint = PFP.get_value(
            _gen_component(sys, "ThermalStandard", ids[2]), :reactive_power_setpoint)
        @test setpoint ≈ 5.0
        reader = _reader(dir)
        for (entry, axis, value) in (
            ("PowerFlowGeneratorReactivePower", "ThermalStandard__reactive_power",
                setpoint / 50.0),
            ("PowerFlowGeneratorActivePower", "ThermalStandard__active_power",
                30.0 / 50.0),
        )
            read_back = Dict(
                zip(
                    vec(IS.get_ids(_axis(reader, axis))),
                    vec(_read(reader, entry, "ThermalStandard")),
                ),
            )
            @test read_back[ids[2]] ≈ value
        end
    end
end

@testset "Generators: a swing machine's P row equals its PG" begin
    pm = PFP.PowerModelsData(GENERATORS_MATPOWER)
    # Bus 1 is the REF bus; bus 2 becomes an area slack bus.
    pm.data["bus"][2]["area_slack"] = true
    (sys, rec) = PFP._build_power_flow_case(pm)
    ids = _gen_ids_by_bus(sys)
    p = _by_id(_dataset(rec, "PowerFlowGeneratorActivePower", "ThermalStandard"))
    @test p[ids[1]] ≈ 60.5 / 50.0
    @test p[ids[2]] ≈ 30.0 / 50.0
end

@testset "Generators: a machine replaced by a dynamics source has rows under Source" begin
    pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "ThreeBusNetwork.raw"))
    replaced = only(g for g in values(pm.data["gen"]) if g["gen_bus"] == 102)
    replaced["qg"] = 0.3
    dyr = PFP.parse_dyr(joinpath(DATA_DIR, "psse_dyr", "TestGENCLS.dyr"))
    (sys, rec) = PFP._build_power_flow_case(pm; dyr = dyr)
    source = only(PFP.get_components(sys, "Source"))
    for (entry, value) in (
        # PG 100 MW on the 100 MVA base, and the QG set above.
        ("PowerFlowGeneratorActivePower", 1.0),
        ("PowerFlowGeneratorReactivePower", 0.3),
    )
        ds = _dataset(rec, entry, "Source")
        @test ds.ids == [PFP.get_value(source, :id)]
        @test ds.values ≈ [value]
        @test _dataset(rec, entry, "ThermalStandard").names ==
              ["generator-101-1", "generator-103-1"]
    end
end

@testset "Generators: values equal natural MW over the system base, not the device base" begin
    # baseMVA is 50 and the MBASE values are 100 (bus 1) and 25 (bus 2).
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(GENERATORS_MATPOWER))
    ids = _gen_ids_by_bus(sys)
    q = _by_id(_dataset(rec, "PowerFlowGeneratorReactivePower", "ThermalStandard"))
    p = _by_id(_dataset(rec, "PowerFlowGeneratorActivePower", "ThermalStandard"))
    @test p[ids[1]] ≈ 60.5 / 50.0
    @test q[ids[1]] ≈ 16.0 / 50.0
    @test q[ids[2]] ≈ 5.0 / 50.0
end

@testset "Generators: the artifact passes the power convention" begin
    dir = mktempdir()
    sys = PFP.write_power_flow_case(dir, GENERATORS_MATPOWER)
    ids = _gen_ids_by_bus(sys)
    reader = _reader(dir)
    model = only(IS.get_models(IS.get_document(reader)))
    names = Set(IS.get_name.(IS.get_datasets(model)))
    @test "PowerFlowGeneratorReactivePower__ThermalStandard" in names
    @test "PowerFlowGeneratorActivePower__ThermalStandard" in names
    q_axis = _axis(reader, "ThermalStandard__reactive_power")
    p_axis = _axis(reader, "ThermalStandard__active_power")
    @test vec(IS.get_ids(q_axis)) == [ids[1], ids[2], ids[3]]
    @test vec(IS.get_ids(p_axis)) == [ids[1], ids[2], ids[3]]
end

@testset "Generators: the generator entries must list each device once" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(GENERATORS_MATPOWER))
    ds = _dataset(rec, "PowerFlowGeneratorReactivePower", "ThermalStandard")
    PFP.record_output!(
        rec, "PowerFlowGeneratorReactivePower", "ThermalStandard",
        ds.ids[1], ds.names[1], 0.0,
    )
    @test_throws r"more than one value" PFP._write_artifact(mktempdir(), sys, rec)
    PFP.get_datasets(rec)[("PowerFlowGeneratorReactivePower", "ThermalStandard")] =
        PFP.RecordedDataset([999_999], ["nobody"], [0.0])
    @test_throws r"no ThermalStandard in the document" PFP._write_artifact(
        mktempdir(), sys, rec)
end

@testset "Generators: a reservoir hydro generator is recorded as a HydroDispatch" begin
    pm = PFP.PowerModelsData(GENERATORS_MATPOWER)
    pm.data["gen"][2]["fuel"] = "HYDRO"
    pm.data["gen"][2]["type"] = "HY"
    (sys, rec) = PFP._build_power_flow_case(pm)
    hydro = only(PFP.get_components(sys, "HydroDispatch"))
    for (entry, value) in (
        ("PowerFlowGeneratorReactivePower", 5.0 / 50.0),
        ("PowerFlowGeneratorActivePower", 30.0 / 50.0),
    )
        ds = _dataset(rec, entry, "HydroDispatch")
        @test ds.ids == [PFP.get_value(hydro, :id)]
        @test ds.values ≈ [value]
        @test !((entry, "HydroTurbine") in keys(PFP.get_datasets(rec)))
    end
end

@testset "Generators: ACTIVSg2000.m parses with rows for hydro under HydroDispatch" begin
    (sys, rec) = PFP._build_power_flow_case(
        PFP.PowerModelsData(joinpath(MATPOWER_DIR, "ACTIVSg2000.m")))
    # The case has 25 hydro machines, 20 of them in service, on a 100 MVA base.
    hydro = PFP.get_components(sys, "HydroDispatch")
    @test length(hydro) == 25
    in_service = [h for h in hydro if PFP.get_value(h, :available)]
    q = _dataset(rec, "PowerFlowGeneratorReactivePower", "HydroDispatch")
    p = _dataset(rec, "PowerFlowGeneratorActivePower", "HydroDispatch")
    @test length(q.ids) == 20
    @test Set(q.ids) == Set(PFP.get_value(h, :id) for h in in_service)
    @test p.ids == q.ids
    p_by_id = _by_id(p)
    for h in in_service
        @test p_by_id[PFP.get_value(h, :id)] ≈
              PFP.get_value(h, :active_power_setpoint) / 100.0
    end
    @test !any(type == "HydroTurbine" for (_, type) in keys(PFP.get_datasets(rec)))
end

@testset "Generators: the P and Q entries must list the same machines" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(GENERATORS_MATPOWER))
    @test isnothing(PFP._check_coverage(sys, rec))
    p = _dataset(rec, "PowerFlowGeneratorActivePower", "ThermalStandard")
    dropped = p.ids[end]
    keep = 1:(length(p.ids) - 1)
    PFP.get_datasets(rec)[("PowerFlowGeneratorActivePower", "ThermalStandard")] =
        PFP.RecordedDataset(p.ids[keep], p.names[keep], p.values[keep])
    message =
        "PowerFlowGeneratorActivePower and PowerFlowGeneratorReactivePower on " *
        "ThermalStandard list different components; ids that differ: $dropped"
    @test_throws ArgumentError(message) PFP._check_coverage(sys, rec)
end

@testset "Generators: a type with Q rows and no P rows throws" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(GENERATORS_MATPOWER))
    q = _dataset(rec, "PowerFlowGeneratorReactivePower", "ThermalStandard")
    delete!(PFP.get_datasets(rec), ("PowerFlowGeneratorActivePower", "ThermalStandard"))
    message =
        "PowerFlowGeneratorActivePower and PowerFlowGeneratorReactivePower on " *
        "ThermalStandard list different components; ids that differ: " *
        join(sort(q.ids), ", ")
    @test_throws ArgumentError(message) PFP._check_coverage(sys, rec)
end

@testset "Generators: a type recorded in one entry only throws" begin
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(GENERATORS_MATPOWER))
    p = _dataset(rec, "PowerFlowGeneratorActivePower", "ThermalStandard")
    only_p = PFP.RecordedOutputs("matpower")
    for (id, name, value) in zip(p.ids, p.names, p.values)
        PFP.record_output!(
            only_p, "PowerFlowGeneratorActivePower", "ThermalStandard", id, name, value)
    end
    message =
        "PowerFlowGeneratorActivePower and PowerFlowGeneratorReactivePower on " *
        "ThermalStandard list different components; ids that differ: " *
        join(sort(p.ids), ", ")
    @test_throws ArgumentError(message) PFP._check_coverage(sys, only_p)
end

@testset "Artifact: a null machine setpoint has its row in the artifact" begin
    dyr_pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "ThreeBusNetwork.raw"))
    dyr = PFP.parse_dyr(joinpath(DATA_DIR, "psse_dyr", "TestGENCLS.dyr"))
    cases = (
        ("14-bus", PFP._build_power_flow_case(fourteen_bus_pm_data())),
        (
            "generators",
            PFP._build_power_flow_case(PFP.PowerModelsData(GENERATORS_MATPOWER)),
        ),
        ("dyr", PFP._build_power_flow_case(dyr_pm; dyr = dyr)),
    )
    for (label, (sys, rec)) in cases
        null_p = Set{Tuple{String, Int}}()
        null_q = Set{Tuple{String, Int}}()
        for type in ("ThermalStandard", "Source", "HydroDispatch", "RenewableDispatch",
            "RenewableNonDispatch")
            for c in PFP.get_components(sys, type)
                if !PFP.get_value(c, :available)
                    continue
                end
                id = PFP.get_value(c, :id)
                for (field, entry, nulls) in (
                    (:active_power_setpoint, "PowerFlowGeneratorActivePower", null_p),
                    (:reactive_power_setpoint, "PowerFlowGeneratorReactivePower", null_q),
                )
                    if isnothing(PFP.get_value(c, field))
                        push!(nulls, (type, id))
                        rows = PFP.get_datasets(rec)[(entry, type)].ids
                        @test id in rows
                    end
                end
            end
        end
        @test !isempty(null_p)
        @test !isempty(null_q)
    end
end
