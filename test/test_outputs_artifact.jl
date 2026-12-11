const SOLVED_MATPOWER = joinpath(@__DIR__, "fixtures", "matpower_solved_antiparallel.m")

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
