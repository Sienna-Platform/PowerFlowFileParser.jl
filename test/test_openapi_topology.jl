@testset "build_openapi_system reads topology, loads, generation, branches, transformers, switches/breakers, dc lines, shunts, and attributes" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    @test PFP.component_type_names(sys) == [
        "ACBus", "Arc", "Area", "DiscreteControlledACBranch", "FACTSControlDevice",
        "FixedAdmittance", "Line", "LoadZone", "StandardLoad", "SwitchedAdmittance",
        "ThermalStandard", "ThreeWindingTransformer", "TransformerCircuit",
        "TwoTerminalLCCLine", "TwoWindingTransformer",
    ]
    @test length(PFP.get_components(sys, "ACBus")) == 22
    @test length(PFP.get_components(sys, "Area")) == 1
    @test length(PFP.get_components(sys, "LoadZone")) == 1
    # Coefficient-level assertions live in the per-reader test files
    # (test_openapi_load.jl, test_openapi_generation.jl, test_openapi_branch.jl,
    # test_openapi_dc_shunt.jl, test_openapi_switch.jl, test_openapi_attributes.jl);
    # this just locks in the component census.
    @test length(PFP.get_components(sys, "StandardLoad")) == 13
    @test length(PFP.get_components(sys, "ThermalStandard")) == 7
    @test length(PFP.get_components(sys, "Line")) == 20
    @test length(PFP.get_components(sys, "TwoWindingTransformer")) == 3
    @test length(PFP.get_components(sys, "ThreeWindingTransformer")) == 2
    @test length(PFP.get_components(sys, "TransformerCircuit")) == 9
    @test length(PFP.get_components(sys, "TwoTerminalLCCLine")) == 1
    @test length(PFP.get_components(sys, "FixedAdmittance")) == 4
    @test length(PFP.get_components(sys, "SwitchedAdmittance")) == 2
    @test length(PFP.get_components(sys, "FACTSControlDevice")) == 1
    @test length(PFP.get_components(sys, "DiscreteControlledACBranch")) == 2
    @test length(PFP.get_supplemental_attributes(sys, "ImpedanceCorrectionData")) == 8
end

@testset "build_openapi_system errors on a genuinely unknown, non-empty pm dict section" begin
    data = fourteen_bus_pm_data().data
    data["totally_unknown_section"] = Dict{String, Any}("1" => Dict{String, Any}())
    pm_data = PFP.PowerModelsData(data)
    err = try
        PFP.build_openapi_system(pm_data)
        nothing
    catch e
        e
    end
    @test err isa IS.DataFormatError
    @test occursin("totally_unknown_section", err.msg)
    @test occursin("(1)", err.msg)
end

@testset "_check_unconsumed_sections passes for every section either consumed or on KNOWN_UNCONSUMED_PM_SECTIONS" begin
    data = fourteen_bus_pm_data().data
    only_known = Dict{String, Any}(
        (key => data[key] for key in PFP._CONSUMED_PM_SECTIONS if haskey(data, key))...,
    )
    for (key, _) in PFP.KNOWN_UNCONSUMED_PM_SECTIONS
        only_known[key] = Dict{String, Any}("1" => Dict{String, Any}())
    end
    only_known["baseMVA"] = data["baseMVA"]
    only_known["source_type"] = data["source_type"]
    only_known["per_unit"] = data["per_unit"]
    # Does not throw.
    PFP._check_unconsumed_sections(only_known)
end

@testset "_check_unconsumed_sections passes for scalar pm dict keys and empty sections" begin
    data = fourteen_bus_pm_data().data
    only_consumed = Dict{String, Any}(
        "bus" => data["bus"],
        "totally_unknown_but_empty" => Dict{String, Any}(),
        "baseMVA" => data["baseMVA"],
        "source_type" => data["source_type"],
        "per_unit" => data["per_unit"],
    )
    # Does not throw: an empty section, even an unrecognized one, carries no absent
    # components to warn about.
    PFP._check_unconsumed_sections(only_consumed)
end

@testset "every KNOWN_UNCONSUMED_PM_SECTIONS entry carries a non-empty reason" begin
    for (key, reason) in PFP.KNOWN_UNCONSUMED_PM_SECTIONS
        @test !isempty(strip(reason))
    end
end

@testset "LoadZone peak sums bus loads and converts system pu to MW/MVAr" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    zone = only(PFP.get_components(sys, "LoadZone"))
    # Cross-checked against PowerSystemCaseBuilder's oracle: 34.8 / -8.62 pu on a
    # 100 MVA base.
    @test PFP.get_value(zone, :peak_active_power) ≈ 3480.0
    @test PFP.get_value(zone, :peak_reactive_power) ≈ -862.0
    @test PFP.get_value(zone, :base_power) == 100.0
end

@testset "Area leaves peak absent, matching the oracle's asymmetry with LoadZone" begin
    # Unlike LoadZone, `_ensure_area!` never sums bus loads onto an Area, and the new
    # immutable model no longer defaults an unset optional field to zero (see "unset
    # properties are absent, not null" in test_openapi_serialize.jl) — so the field
    # this component never staged stays genuinely `Absent`, not a phantom 0.0.
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    area = only(PFP.get_components(sys, "Area"))
    @test PFP.get_value(area, :peak_active_power) === PFP.ABSENT
    @test PFP.get_value(area, :peak_reactive_power) === PFP.ABSENT
    @test PFP.get_value(area, :base_power) == 100.0
end

@testset "ACBus fields come off the pm dict with the declared units" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    data = fourteen_bus_pm_data().data
    reg = PFP.get_registry(sys)
    for bus in PFP.get_components(sys, "ACBus")
        number = PFP.get_value(bus, :number)
        d = data["bus"][number]
        @test PFP.get_value(bus, :base_voltage) == d["base_kv"]
        @test PFP.get_value(bus, :voltage_limits).min == d["vmin"]
        @test PFP.get_value(bus, :voltage_limits).max == d["vmax"]
        @test PFP.get_bus_id(reg, number) == PFP.get_value(bus, :id)
    end
end

@testset "ACBus resolves area and load zone to registered ids" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    reg = PFP.get_registry(sys)
    area_id = PFP.get_id(reg, "Area", "1")
    zone_id = PFP.get_id(reg, "LoadZone", "1")
    for bus in PFP.get_components(sys, "ACBus")
        @test PFP.get_value(bus, :area) == area_id
        @test PFP.get_value(bus, :load_zone) == zone_id
    end
end

@testset "bus_type 3 (REF) maps to the schema's REF string" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    data = fourteen_bus_pm_data().data
    for bus in PFP.get_components(sys, "ACBus")
        number = PFP.get_value(bus, :number)
        expected = PFP._bustype_name(Int(data["bus"][number]["bus_type"]))
        @test PFP.get_value(bus, :bustype) == expected
    end
end

@testset "an unavailable bus (bus_status = false) sets available = false" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    data = fourteen_bus_pm_data().data
    for bus in PFP.get_components(sys, "ACBus")
        number = PFP.get_value(bus, :number)
        @test PFP.get_value(bus, :available) ==
              Bool(get(data["bus"][number], "bus_status", true))
    end
end

@testset "area_slack overrides bus_type to SLACK" begin
    pm_data =
        PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "v35_area_slack_variants.raw"))
    sys = PFP.build_openapi_system(pm_data)
    reg = PFP.get_registry(sys)
    buses = PFP.get_components(sys, "ACBus")
    slack_bus = only(b for b in buses if PFP.get_value(b, :number) == 2)
    @test PFP.get_value(slack_bus, :bustype) == "SLACK"
    other = [b for b in buses if PFP.get_value(b, :number) != 2]
    @test all(b -> PFP.get_value(b, :bustype) != "SLACK", other)
end

@testset "ACBus carries its pm dict entry's ext" begin
    pm = fourteen_bus_pm_data()
    for (number, d) in pm.data["bus"]
        d["ext"] = Dict{String, Any}("mRID" => "bus-$number")
    end
    sys = PFP.build_openapi_system(pm)
    for bus in PFP.get_components(sys, "ACBus")
        ext = PFP.get_ext(sys, PFP.get_value(bus, :id))
        @test ext == Dict{String, Any}("mRID" => "bus-$(PFP.get_value(bus, :number))")
    end
end

@testset "Area.ext carries PSS/E AREA DATA metadata matched by area_number" begin
    pm_data =
        PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "v35_area_slack_variants.raw"))
    data = pm_data.data
    # Every bus in this fixture is area=1; area_interchange's area_number=1 record names
    # bus 2 as the area slack, with a zero net/tolerance interchange of 0.0/10.0.
    @test all(d -> d["area"] == 1, values(data["bus"]))
    area1_d = only(v for v in values(data["area_interchange"]) if v["area_number"] == 1)
    @test area1_d["bus_number"] == 2
    @test area1_d["area_name"] == "AREA1       "

    sys = PFP.build_openapi_system(pm_data)
    area = only(PFP.get_components(sys, "Area"))
    ext = PFP.get_ext(sys, PFP.get_value(area, :id))
    @test ext["ARNAME"] == "AREA1"  # strip()'d, unlike the raw fixed-width field
    @test ext["I"] == "1"
    @test ext["ISW"] == "2"
    @test !haskey(ext, "PDES")
    @test ext["PTOL"] == area1_d["tol_interchange"]
end

@testset "_has_area_interchange is false without a source_type/area_interchange/matching area_number" begin
    pm_data =
        PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "v35_area_slack_variants.raw"))
    data = pm_data.data
    @test !PFP._has_area_interchange(data, "999", string)  # no area_number == "999"
    @test !PFP._has_area_interchange(Dict{String, Any}(), "1", string)  # no source_type
    matpower_data = merge(data, Dict{String, Any}("source_type" => "matpower"))
    @test !PFP._has_area_interchange(matpower_data, "1", string)  # oracle-matched: pti only
end

@testset "_bustype_name rejects a code outside PowerModels' 1-4 range" begin
    @test PFP._bustype_name(1) == "PQ"
    @test PFP._bustype_name(4) == "ISOLATED"
    @test_throws IS.DataFormatError PFP._bustype_name(5)
    @test_throws IS.DataFormatError PFP._bustype_name(0)
end

@testset "bus_name_formatter, area_name_formatter and loadzone_name_formatter thread through" begin
    sys = PFP.build_openapi_system(
        fourteen_bus_pm_data();
        bus_name_formatter = d -> "BUS_$(d["bus_i"])",
        area_name_formatter = a -> "AREA_$a",
        loadzone_name_formatter = z -> "ZONE_$z",
    )
    reg = PFP.get_registry(sys)
    @test PFP.has_id(reg, "ACBus", "BUS_101")
    @test PFP.has_id(reg, "Area", "AREA_1")
    @test PFP.has_id(reg, "LoadZone", "ZONE_1")
end

@testset "add_arc! deduplicates a bus pair regardless of direction" begin
    # Topology only (no branches/transformers/dc lines) so the Arc census this test
    # asserts is self-contained; `build_openapi_system` creates real arcs of its own,
    # which would make a fixed expected count fragile.
    data = fourteen_bus_pm_data().data
    sys = PFP.OpenAPISystem(Float64(data["baseMVA"]))
    PFP.read_loadzones!(sys, data)
    PFP.read_bus!(sys, PFP.RecordedOutputs(data["source_type"]), data)
    reg = PFP.get_registry(sys)
    from_id = PFP.get_bus_id(reg, 101)
    to_id = PFP.get_bus_id(reg, 102)
    id1 = PFP.add_arc!(sys, from_id, to_id)
    id2 = PFP.add_arc!(sys, from_id, to_id)
    id3 = PFP.add_arc!(sys, to_id, from_id)
    @test id1 == id2
    @test id1 != id3
    @test length(PFP.get_components(sys, "Arc")) == 2
    arc = first(a for a in PFP.get_components(sys, "Arc") if PFP.get_value(a, :id) == id1)
    @test PFP.get_value(arc, :from_id) == from_id
    @test PFP.get_value(arc, :to_id) == to_id
end

@testset "the emitted document round-trips through PC and validates" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    path = joinpath(mktempdir(), "fourteen_bus.json")
    PFP.to_json(sys, path)
    doc = PFP.PC.read_document(path)
    @test length(PFP.PC.get_components(doc, "ACBus")) == 22
    @test length(PFP.PC.get_components(doc, "Area")) == 1
    @test length(PFP.PC.get_components(doc, "LoadZone")) == 1
    @test length(PFP.PC.get_components(doc, "StandardLoad")) == 13
    @test length(PFP.PC.get_components(doc, "ThermalStandard")) == 7
    @test length(PFP.PC.get_components(doc, "Line")) == 20
    @test length(PFP.PC.get_components(doc, "TwoWindingTransformer")) == 3
    @test length(PFP.PC.get_components(doc, "ThreeWindingTransformer")) == 2
    @test length(PFP.PC.get_components(doc, "TwoTerminalLCCLine")) == 1
    @test length(PFP.PC.get_components(doc, "FixedAdmittance")) == 4
    @test length(PFP.PC.get_components(doc, "SwitchedAdmittance")) == 2
    @test length(PFP.PC.get_components(doc, "FACTSControlDevice")) == 1
    @test length(PFP.PC.get_components(doc, "DiscreteControlledACBranch")) == 2
    @test length(PFP.PC.get_supplemental_attributes(doc, "ImpedanceCorrectionData")) == 8
    # GeographicInfo stays empty: "substation" is allow-listed
    # (`KNOWN_UNCONSUMED_PM_SECTIONS`, build.jl), not implemented.
    @test isempty(PFP.PC.get_components(doc, "GeographicInfo"))
end

@testset "build_openapi_system rejects a pm dict with no buses" begin
    pm_data = PFP.PowerModelsData(
        Dict{String, Any}("bus" => Dict{String, Any}(), "baseMVA" => 100.0),
    )
    @test_throws IS.DataFormatError PFP.build_openapi_system(pm_data)
end

@testset "Area schedule and off-area loads come from PSS/E AREA and LOAD records" begin
    pm_data = PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "v35_off_area_load.raw"))
    sys = PFP.build_openapi_system(pm_data)
    areas = Dict(
        PFP.get_value(a, :name) => a for a in PFP.get_components(sys, "Area")
    )
    load = only(PFP.get_components(sys, "StandardLoad"))
    area1 = areas["1"]
    area2 = areas["2"]
    # Bus 3 is in area 2; its load belongs to area 1, so area 1 owns the off-area load.
    @test PFP.get_value(area1, :scheduled_net_interchange) == 25.5
    @test PFP.get_value(area1, :out_of_area_load_ids) == [PFP.get_value(load, :id)]
    # Area 2 has no AREA INTERCHANGE record.
    @test isnothing(PFP.get_value(area2, :scheduled_net_interchange))
    @test isempty(PFP.get_value(area2, :out_of_area_load_ids))
    @test !haskey(PFP.get_ext(sys, PFP.get_value(area1, :id)), "PDES")
end

@testset "Area schedule and off-area loads survive a custom area_name_formatter" begin
    pm_data = PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "v35_off_area_load.raw"))
    sys = PFP.build_openapi_system(pm_data; area_name_formatter = n -> "Area$n")
    areas = Dict(PFP.get_value(a, :name) => a for a in PFP.get_components(sys, "Area"))
    load = only(PFP.get_components(sys, "StandardLoad"))
    @test PFP.get_value(areas["Area1"], :scheduled_net_interchange) == 25.5
    @test PFP.get_value(areas["Area1"], :out_of_area_load_ids) ==
          [PFP.get_value(load, :id)]
    @test isnothing(PFP.get_value(areas["Area2"], :scheduled_net_interchange))
    @test PFP.get_ext(sys, PFP.get_value(areas["Area1"], :id))["ISW"] == "2"
end

@testset "an off-area load may belong to an area that has no buses" begin
    # The load's area holds no bus. The Area is created from the load, with its AREA
    # INTERCHANGE schedule when a record exists and without one when it does not.
    raw = read_fixture(joinpath(@__DIR__, "fixtures", "v35_off_area_load.raw"))
    load_record = "     3,'1 ',   1,   1,   1,"
    area_record = "     1,     2,    25.500,    10.000,'AREA1       '\n"
    @test occursin(load_record, raw) && occursin(area_record, raw)
    busless = replace(raw, load_record => "     3,'1 ',   1,   9,   1,")
    for (label, text, schedule) in (
        ("with an AREA record",
            replace(busless,
                area_record =>
                    area_record *
                    "     9,     1,    12.000,    10.000,'AREA9       '\n"),
            12.0),
        ("without an AREA record", busless, nothing),
    )
        @testset "$label" begin
            path = joinpath(mktempdir(), "busless_area.raw")
            write(path, text)
            sys = PFP.build_openapi_system(PFP.PowerModelsData(path))
            areas =
                Dict(PFP.get_value(a, :name) => a for a in PFP.get_components(sys, "Area"))
            load = only(PFP.get_components(sys, "StandardLoad"))
            @test PFP.get_value(areas["9"], :out_of_area_load_ids) ==
                  [PFP.get_value(load, :id)]
            @test PFP.get_value(areas["9"], :scheduled_net_interchange) == schedule
            @test isempty(PFP.get_value(areas["1"], :out_of_area_load_ids))
        end
    end
end

"""The 14-bus fixture and its generator at PV bus 110, whose limits a test rewrites."""
function _fourteen_bus_pm_with_pv_machine()
    pm = fourteen_bus_pm_data()
    gen = only(g for g in values(pm.data["gen"]) if g["gen_bus"] == 110)
    return pm, gen
end

function _acbus(sys, number::Int)
    return only(
        b for b in PFP.get_components(sys, "ACBus") if PFP.get_value(b, :number) == number
    )
end

"""The `field` of the `type_name` component called `name`."""
function _component_value(sys, type_name::String, name::String, field::Symbol)
    component = only(
        c for c in PFP.get_components(sys, type_name) if PFP.get_value(c, :name) == name
    )
    return PFP.get_value(component, field)
end

@testset "a machine at a PV bus regulates whatever its reactive limits" begin
    # QG of the machine at bus 110 is 2708.623 MVAr; regulating, it has no Q setpoint.
    for (label, qmin, qmax) in (
        ("qmax > qmin", -0.5, 0.5),
        ("qmin == qmax", 0.5, 0.5),
        ("both limits zero", 0.0, 0.0),
        ("qmax < qmin", 0.5, -0.5),
    )
        @testset "$label" begin
            pm, gen = _fourteen_bus_pm_with_pv_machine()
            gen["qmin"] = qmin
            gen["qmax"] = qmax
            gen["vg"] = 1.03
            @test PFP._gen_regulates_voltage(PFP._bus_types(pm.data), gen)
            @test PFP._bus_voltage_setpoints(pm.data) ==
                  Dict(101 => 1.0, 108 => 1.0, 110 => 1.03)
            sys = PFP.build_openapi_system(pm)
            @test PFP.get_value(_acbus(sys, 110), :bustype) == "PV"
            @test PFP.get_value(_acbus(sys, 110), :voltage_setpoint) == 1.03
            @test isnothing(
                _component_value(
                    sys, "ThermalStandard", "generator-110-1", :reactive_power_setpoint,
                ),
            )
        end
    end
end

@testset "a machine with a non-finite reactive limit regulates" begin
    for (qmin, qmax) in ((-Inf, 0.5), (-0.5, Inf), (-Inf, Inf), (NaN, 0.5), (-0.5, NaN))
        pm, gen = _fourteen_bus_pm_with_pv_machine()
        gen["qmin"] = qmin
        gen["qmax"] = qmax
        gen["vg"] = 1.03
        @test PFP._gen_regulates_voltage(PFP._bus_types(pm.data), gen)
        @test PFP._bus_voltage_setpoints(pm.data) ==
              Dict(101 => 1.0, 108 => 1.0, 110 => 1.03)
    end
end

@testset "a machine with WMOD 2 or 3 does not regulate, whatever its reactive limits" begin
    for mode in (2, 3), (qmin, qmax) in ((-0.5, 0.5), (0.5, 0.5))
        @testset "WMOD $mode, limits ($qmin, $qmax)" begin
            pm, gen = _fourteen_bus_pm_with_pv_machine()
            gen["m_control_mode"] = mode
            gen["qmin"] = qmin
            gen["qmax"] = qmax
            @test !PFP._gen_regulates_voltage(PFP._bus_types(pm.data), gen)
            @test PFP._bus_voltage_setpoints(pm.data) == Dict(101 => 1.0, 108 => 1.0)
            sys = PFP.build_openapi_system(pm)
            @test isnothing(PFP.get_value(_acbus(sys, 110), :voltage_setpoint))
            @test _component_value(
                sys, "ThermalStandard", "generator-110-1", :reactive_power_setpoint,
            ) ≈ 2708.623
        end
    end
end

"""The 14-bus fixture's machine `id` at bus `bus`."""
function _fourteen_bus_machine(pm, bus::Int, id::String)
    return only(
        g for g in values(pm.data["gen"]) if
        g["gen_bus"] == bus && strip(g["source_id"][3]) == id
    )
end

"""`build_openapi_system(pm)`, after checking that `message` is its only warning."""
function _build_with_only_warning(pm, message::String)
    return @test_logs (:warn, message) min_level = Logging.Warn PFP.build_openapi_system(pm)
end

"""What `build_openapi_system(pm)` throws, or `nothing` when it builds."""
function _build_error(pm)
    return try
        PFP.build_openapi_system(pm)
        nothing
    catch e
        e
    end
end

"""The RAW file `source` with each `old => new` applied once, after checking `old` is there."""
function _edited_raw(source::AbstractString, edits::Pair{String, String}...)
    raw = read_fixture(source)
    for (old, new) in edits
        @test count(old, raw) == 1
        raw = replace(raw, old => new)
    end
    path = joinpath(mktempdir(), basename(source))
    write(path, raw)
    return PFP.PowerModelsData(path)
end

"""The 14-bus fixture with each `old => new` applied once, after checking `old` is there."""
_edited_fourteen_bus(edits::Pair{String, String}...) =
    _edited_raw(FOURTEEN_BUS_FIXTURE, edits...)

const VSC_LINE_FIXTURE = joinpath(@__DIR__, "fixtures", "synthetic_v35_vsc_line.raw")

# The from converter of VSCLINE1, at bus 1, under AC voltage control with VSREG 0.
const VSC_FROM_CONVERTER = "     1, 1, 1, 150.000,1.00000,1000.0000,1.5000,  0.00, 250.00, 1000.00,0.5000, 100.00,-100.00,   0,"

@testset "two local machines with different VS" begin
    pm = fourteen_bus_pm_data()
    _fourteen_bus_machine(pm, 101, "1")["vg"] = 1.02
    _fourteen_bus_machine(pm, 101, "2")["vg"] = 1.03
    sys = _build_with_only_warning(
        pm,
        "Bus 101 is regulated to two different voltages: " *
        "generator 'generator-101-1' at bus 101 (regulated bus 101) asks for 1.02 pu, " *
        "generator 'generator-101-2' at bus 101 (regulated bus 101) asks for 1.03 pu; " *
        "keeping 1.02 pu",
    )
    @test PFP.get_value(_acbus(sys, 101), :voltage_setpoint) == 1.02
end

@testset "two remote machines on one bus with different VS" begin
    pm = fourteen_bus_pm_data()
    for (bus, vs) in ((108, 1.03), (110, 1.02))
        machine = _fourteen_bus_machine(pm, bus, "1")
        machine["regulated_bus_number"] = 104
        machine["vg"] = vs
    end
    sys = _build_with_only_warning(
        pm,
        "Bus 104 is regulated to two different voltages: " *
        "generator 'generator-108-1' at bus 108 (regulated bus 104) asks for 1.03 pu, " *
        "generator 'generator-110-1' at bus 110 (regulated bus 104) asks for 1.02 pu; " *
        "keeping 1.03 pu",
    )
    @test PFP.get_value(_acbus(sys, 104), :voltage_setpoint) == 1.03
end

@testset "a local and a remote machine with different VS" begin
    pm = fourteen_bus_pm_data()
    machine = _fourteen_bus_machine(pm, 110, "1")
    machine["regulated_bus_number"] = 101
    machine["vg"] = 1.02
    sys = _build_with_only_warning(
        pm,
        "Bus 101 is regulated to two different voltages: " *
        "generator 'generator-101-1' at bus 101 (regulated bus 101) asks for 1.0 pu, " *
        "generator 'generator-110-1' at bus 110 (regulated bus 101) asks for 1.02 pu; " *
        "keeping 1.0 pu",
    )
    @test PFP.get_value(_acbus(sys, 101), :voltage_setpoint) == 1.0
end

@testset "a FACTS device keeps its VS against a machine without a reactive power range" begin
    pm = fourteen_bus_pm_data()
    @test only(values(pm.data["facts"]))["voltage_setpoint"] == 1.0
    merge!(
        _fourteen_bus_machine(pm, 108, "1"),
        Dict{String, Any}("qmin" => 0.5, "qmax" => 0.5, "vg" => 1.01),
    )
    sys = _build_with_only_warning(
        pm,
        "Bus 108 is regulated to two different voltages: " *
        "generator 'generator-108-1' at bus 108 (regulated bus 108) asks for 1.01 pu, " *
        "FACTS device 'FACTS      1' at bus 108 (regulated bus 108) asks for 1.0 pu; " *
        "keeping 1.0 pu",
    )
    @test PFP.get_value(_acbus(sys, 108), :voltage_setpoint) == 1.0
end

@testset "VS values that differ in the last bit conflict" begin
    pm = fourteen_bus_pm_data()
    _fourteen_bus_machine(pm, 101, "1")["vg"] = 1.0
    _fourteen_bus_machine(pm, 101, "2")["vg"] = nextfloat(1.0)
    sys = _build_with_only_warning(
        pm,
        "Bus 101 is regulated to two different voltages: " *
        "generator 'generator-101-1' at bus 101 (regulated bus 101) asks for 1.0 pu, " *
        "generator 'generator-101-2' at bus 101 (regulated bus 101) asks for " *
        "$(nextfloat(1.0)) pu; keeping 1.0 pu",
    )
    @test PFP.get_value(_acbus(sys, 101), :voltage_setpoint) == 1.0
end

@testset "two machines with equal reactive limits and different VS keep the first" begin
    # Each edit is (bus, machine id, regulated bus, VS); every edited machine gets
    # qmin == qmax.
    for (label, edits, bus, message) in (
        ("two local machines at REF bus 101",
            ((101, "1", 0, 1.02), (101, "2", 0, 1.03)), 101,
            "Bus 101 is regulated to two different voltages: " *
            "generator 'generator-101-1' at bus 101 (regulated bus 101) asks for 1.02 pu, " *
            "generator 'generator-101-2' at bus 101 (regulated bus 101) asks for 1.03 pu; " *
            "keeping 1.02 pu"),
        ("a remote and a local machine on PV bus 110",
            ((108, "1", 110, 1.03), (110, "1", 0, 1.02)), 110,
            "Bus 110 is regulated to two different voltages: " *
            "generator 'generator-108-1' at bus 108 (regulated bus 110) asks for 1.03 pu, " *
            "generator 'generator-110-1' at bus 110 (regulated bus 110) asks for 1.02 pu; " *
            "keeping 1.03 pu"),
    )
        @testset "$label" begin
            pm = fourteen_bus_pm_data()
            for (bus, id, regulated, vs) in edits
                merge!(
                    _fourteen_bus_machine(pm, bus, id),
                    Dict{String, Any}(
                        "qmin" => 0.5, "qmax" => 0.5,
                        "regulated_bus_number" => regulated, "vg" => vs,
                    ),
                )
            end
            sys = _build_with_only_warning(pm, message)
            @test PFP.get_value(_acbus(sys, bus), :voltage_setpoint) ==
                  last(first(edits))
        end
    end
end

@testset "a machine with a reactive power range keeps its VS against one without" begin
    # Machines 1 and 2 at bus 101 ask for 1.02 and 1.03 pu; only machine `ranged` keeps
    # qmax > qmin.
    for (ranged, kept) in (("2", 1.03), ("1", 1.02))
        @testset "machine $ranged has the range" begin
            pm = fourteen_bus_pm_data()
            for (id, vs) in (("1", 1.02), ("2", 1.03))
                machine = _fourteen_bus_machine(pm, 101, id)
                machine["vg"] = vs
                if id != ranged
                    merge!(machine, Dict{String, Any}("qmin" => 0.5, "qmax" => 0.5))
                end
            end
            sys = _build_with_only_warning(
                pm,
                "Bus 101 is regulated to two different voltages: " *
                "generator 'generator-101-1' at bus 101 (regulated bus 101) asks for 1.02 pu, " *
                "generator 'generator-101-2' at bus 101 (regulated bus 101) asks for 1.03 pu; " *
                "keeping $kept pu",
            )
            @test PFP.get_value(_acbus(sys, 101), :voltage_setpoint) == kept
        end
    end
end

@testset "two machines with the same VS do not conflict" begin
    pm = fourteen_bus_pm_data()
    _fourteen_bus_machine(pm, 101, "1")["vg"] = 1.0
    _fourteen_bus_machine(pm, 101, "2")["vg"] = 1.0
    @test PFP._bus_voltage_setpoints(pm.data) == Dict(101 => 1.0, 108 => 1.0, 110 => 1.0)
    sys = PFP.build_openapi_system(pm)
    @test PFP.get_value(_acbus(sys, 101), :voltage_setpoint) == 1.0
end

"""The message of the error for `device`, whose regulated bus `number` is not in the case."""
function _missing_regulated_bus_message(device::String, number::Int)
    return string(
        IS.DataFormatError("$device regulates bus $number, which is not a bus of the case"),
    )
end

@testset "a regulating machine whose regulated bus is not in the case is an error" begin
    for (label, fields) in (
        ("with qmax > qmin", Dict{String, Any}()),
        ("with qmin == qmax", Dict{String, Any}("qmin" => 0.5, "qmax" => 0.5)),
    )
        @testset "$label" begin
            pm = fourteen_bus_pm_data()
            machine = _fourteen_bus_machine(pm, 110, "1")
            machine["regulated_bus_number"] = 99999
            merge!(machine, fields)
            err = _build_error(pm)
            @test err isa IS.DataFormatError
            @test string(err) == _missing_regulated_bus_message(
                "generator 'generator-110-1' at bus 110", 99999,
            )
        end
    end
end

@testset "a FACTS device whose regulated bus is not in the case is an error" begin
    pm = fourteen_bus_pm_data()
    only(values(pm.data["facts"]))["regulated_bus_number"] = 99999
    err = _build_error(pm)
    @test err isa IS.DataFormatError
    @test string(err) ==
          _missing_regulated_bus_message("FACTS device 'FACTS      1' at bus 108", 99999)
end

@testset "a VSC converter whose regulated bus is not in the case is an error" begin
    pm = _edited_raw(
        VSC_LINE_FIXTURE,
        VSC_FROM_CONVERTER => replace(VSC_FROM_CONVERTER, r"   0,$" => "  99,"),
    )
    @test only(values(pm.data["vscline"]))["regulated_bus_number_from"] == 99
    err = _build_error(pm)
    @test err isa IS.DataFormatError
    @test string(err) ==
          _missing_regulated_bus_message(
        "from converter of VSC line 'VSCLINE1' at bus 1",
        99,
    )
end

@testset "a regulated bus of the case, or zero, is not an error" begin
    pm = fourteen_bus_pm_data()
    _fourteen_bus_machine(pm, 110, "1")["regulated_bus_number"] = 104
    facts = only(values(pm.data["facts"]))
    @test iszero(facts["regulated_bus_number"])
    @test PFP._bus_voltage_setpoints(pm.data) == Dict(101 => 1.0, 104 => 1.0, 108 => 1.0)
    sys = PFP.build_openapi_system(pm)
    remote = Dict(
        PFP.get_value(g, :name) => PFP.get_value(g, :remote_regulated_bus) for
        g in PFP.get_components(sys, "ThermalStandard")
    )
    @test remote["generator-110-1"] == PFP.get_value(_acbus(sys, 104), :id)
    @test isnothing(remote["generator-108-1"])
    @test isnothing(
        PFP.get_value(only(PFP.get_components(sys, "FACTSControlDevice")),
            :remote_regulated_bus),
    )
end

const MISSING_REGULATED_BUS_WARNING = "Regulated bus 99999 is not a bus of the case. The device is taken to regulate its own bus."

@testset "a builder takes a missing regulated bus as the own bus, with a warning" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    reg = PFP.get_registry(sys)
    own = PFP.get_bus_id(reg, 110)
    @test isnothing(PFP._remote_regulated_bus(reg, 0, own))
    @test isnothing(PFP._remote_regulated_bus(reg, 110, own))
    @test PFP._remote_regulated_bus(reg, 104, own) == PFP.get_bus_id(reg, 104)
    @test isnothing(
        @test_logs (:warn, MISSING_REGULATED_BUS_WARNING) PFP._remote_regulated_bus(
            reg, 99999, own,
        )
    )
end

"""`build_openapi_system(pm)`, after checking it warns that regulated bus 99999 is missing."""
function _build_with_missing_bus_warning(pm)
    return @test_logs (:warn, MISSING_REGULATED_BUS_WARNING) match_mode = :any PFP.build_openapi_system(
        pm,
    )
end

@testset "a machine that does not regulate keeps its own bus for a missing regulated bus" begin
    # Bus 102 is PQ; bus 110 is PV, and its only machine regulates it until edited.
    for (kind, bus, fields, setpoints) in (
        ("at a PQ bus", 102, Dict{String, Any}(), Dict(101 => 1.0, 108 => 1.0, 110 => 1.0)),
        ("with WMOD 2", 110, Dict{String, Any}("m_control_mode" => 2),
            Dict(101 => 1.0, 108 => 1.0)),
        ("with WMOD 3", 110, Dict{String, Any}("m_control_mode" => 3),
            Dict(101 => 1.0, 108 => 1.0)),
        ("out of service", 110, Dict{String, Any}("gen_status" => 0),
            Dict(101 => 1.0, 108 => 1.0)),
    )
        @testset "$kind" begin
            pm = fourteen_bus_pm_data()
            machine = _fourteen_bus_machine(pm, bus, "1")
            machine["regulated_bus_number"] = 99999
            merge!(machine, fields)
            @test !PFP._gen_regulates_voltage(PFP._bus_types(pm.data), machine)
            @test PFP._bus_voltage_setpoints(pm.data) == setpoints
            sys = _build_with_missing_bus_warning(pm)
            @test isnothing(
                _component_value(
                    sys, "ThermalStandard", "generator-$bus-1", :remote_regulated_bus,
                ),
            )
        end
    end
end

@testset "a FACTS device that does not regulate keeps its own bus for a missing regulated bus" begin
    # MODE 0 parses as out of service; MODE 2 bypasses the series link.
    for (kind, fields) in (
        ("out of service", Dict{String, Any}("control_mode" => 0, "available" => false)),
        ("bypassed", Dict{String, Any}("control_mode" => 2)),
    )
        @testset "$kind" begin
            pm = fourteen_bus_pm_data()
            facts = only(values(pm.data["facts"]))
            facts["regulated_bus_number"] = 99999
            merge!(facts, fields)
            @test PFP._bus_voltage_setpoints(pm.data) ==
                  Dict(101 => 1.0, 108 => 1.0, 110 => 1.0)
            sys = _build_with_missing_bus_warning(pm)
            device = only(PFP.get_components(sys, "FACTSControlDevice"))
            @test PFP.get_value(device, :available) == Bool(facts["available"])
            @test isnothing(PFP.get_value(device, :remote_regulated_bus))
        end
    end
end

@testset "a VSC converter that does not regulate keeps its own bus for a missing regulated bus" begin
    missing_bus = VSC_FROM_CONVERTER => replace(VSC_FROM_CONVERTER, r"   0,$" => "99999,")
    power_factor = replace(last(missing_bus), "     1, 1, 1," => "     1, 1, 2,")
    out_of_service = "'VSCLINE1    ', 1, 0.0000," => "'VSCLINE1    ', 0, 0.0000,"
    for (kind, edits, available, ac_control) in (
        ("under power factor control", (VSC_FROM_CONVERTER => power_factor,), true,
            "AC_POWER_FACTOR"),
        ("out of service", (missing_bus, out_of_service), false, "AC_VOLTAGE"),
    )
        @testset "$kind" begin
            pm = _edited_raw(VSC_LINE_FIXTURE, edits...)
            @test only(values(pm.data["vscline"]))["regulated_bus_number_from"] == 99999
            sys = _build_with_missing_bus_warning(pm)
            line = only(PFP.get_components(sys, "TwoTerminalVSCLine"))
            @test PFP.get_value(line, :available) == available
            @test PFP.get_value(line, :ac_control_from) == ac_control
            @test isnothing(PFP.get_value(line, :remote_regulated_bus_from))
        end
    end
end

@testset "a switched shunt whose regulated bus is not in the case warns" begin
    pm = fourteen_bus_pm_data()
    shunt = last(first(PFP._sorted_pm_entries(pm.data["switched_shunt"])))
    shunt["regulated_bus_number"] = 99999
    sys = @test_logs (:warn, r"99999") match_mode = :any PFP.build_openapi_system(pm)
    shunt_bus = PFP.get_bus_id(PFP.get_registry(sys), Int(shunt["shunt_bus"]))
    admittance = only(
        a for a in PFP.get_components(sys, "SwitchedAdmittance") if
        PFP.get_value(a, :bus) == shunt_bus
    )
    @test isnothing(PFP.get_value(admittance, :remote_regulated_bus))
end

@testset "a test case with a conflict builds, one with a missing regulated bus does not" begin
    conflict =
        "Bus 1008 is regulated to two different voltages: " *
        "FACTS device '2' at bus 1008 (regulated bus 1008) asks for 1.03376 pu, " *
        "to converter of VSC line 'VSCDC Ln 1' at bus 1008 (regulated bus 1008) " *
        "asks for 1.021 pu; keeping 1.03376 pu"
    sys = @test_logs (:warn, conflict) match_mode = :any PFP.build_openapi_system(
        PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, "frankenstein_70.raw")),
    )
    @test PFP.get_value(_acbus(sys, 1008), :voltage_setpoint) == 1.03376
    unknown_bus_case =
        joinpath(@__DIR__, "fixtures", "case25_v35_unknown_regulated_buses.raw")
    err = _build_error(PFP.PowerModelsData(unknown_bus_case))
    @test err isa IS.DataFormatError
    @test string(err) == string(
        IS.DataFormatError(
            "FACTS device 'FACTS_DVCE_1' at bus 220 regulates bus 153, " *
            "which is not a bus of the case",
        ),
    )
end

@testset "equal VS values never conflict" begin
    # Bus 101's two machines write VS as 1.0 and 1.00; the machine at bus 110 regulates bus
    # 101 remotely with VS 1.000.
    pm = _edited_fourteen_bus(
        "   101,'1 ',  2088.167, -2446.801,  9999.000, -9999.000,1.00000,     0," => "   101,'1 ',  2088.167, -2446.801,  9999.000, -9999.000,1.0,     0,",
        "   101,'2 ',  1089.478, -1276.592,  9999.000, -9999.000,1.00000,     0," => "   101,'2 ',  1089.478, -1276.592,  9999.000, -9999.000,1.00,     0,",
        "   110,'1 ',   300.000,  2708.623,  9999.000, -9999.000,1.00000,     0," => "   110,'1 ',   300.000,  2708.623,  9999.000, -9999.000,1.000,   101,",
    )
    @test PFP._bus_voltage_setpoints(pm.data) == Dict(101 => 1.0, 108 => 1.0)
    sys = @test_logs min_level = Logging.Warn PFP.build_openapi_system(pm)
    @test PFP.get_value(_acbus(sys, 101), :voltage_setpoint) == 1.0
    @test isnothing(PFP.get_value(_acbus(sys, 110), :voltage_setpoint))
end

@testset "bus types are the file's" begin
    # Bus 102 turns PV with a machine whose QT equals QB, which regulates it to VS 1.0;
    # bus 111 turns PV with its only machine out of service, and an AREA record makes PV
    # bus 110 its area slack.
    pm = _edited_fourteen_bus(
        "   102,'BUS 102     ', 138.0000,1," => "   102,'BUS 102     ', 138.0000,2,",
        "   102,'1 ',   300.000,   -50.000,  9999.000, -9999.000," => "   102,'1 ',   300.000,   -50.000,    50.000,    50.000,",
        "   111,'BUS 111     ', 230.0000,1," => "   111,'BUS 111     ', 230.0000,2,",
        "0.00000E+0, 0.00000E+0,1.00000,1,  100.0,  9999.000, -9999.000,   1,1.0000\n0 / END OF GENERATOR DATA" => "0.00000E+0, 0.00000E+0,1.00000,0,  100.0,  9999.000, -9999.000,   1,1.0000\n0 / END OF GENERATOR DATA",
        "0 / END OF TRANSFORMER DATA, BEGIN AREA DATA\n" =>
            "0 / END OF TRANSFORMER DATA, BEGIN AREA DATA\n" *
            "     1,   110,     0.000,    10.000,'AREA1       '\n",
    )
    @test _fourteen_bus_machine(pm, 111, "1")["gen_status"] == 0
    sys = PFP.build_openapi_system(pm)
    @test PFP.get_value(_acbus(sys, 102), :bustype) == "PV"
    @test PFP.get_value(_acbus(sys, 102), :voltage_setpoint) == 1.0
    @test PFP.get_value(_acbus(sys, 111), :bustype) == "PV"
    @test isnothing(PFP.get_value(_acbus(sys, 111), :voltage_setpoint))
    @test PFP.get_value(_acbus(sys, 110), :bustype) == "SLACK"
    @test PFP.get_value(_acbus(sys, 110), :voltage_setpoint) == 1.0
end

@testset "a remote VS is written onto a PV bus whose own machines regulate elsewhere" begin
    # PV bus 110's machine regulates bus 104; machine 2 of REF bus 101 regulates bus 110.
    pm = _edited_fourteen_bus(
        "   110,'1 ',   300.000,  2708.623,  9999.000, -9999.000,1.00000,     0," => "   110,'1 ',   300.000,  2708.623,  9999.000, -9999.000,1.02000,   104,",
        "   101,'2 ',  1089.478, -1276.592,  9999.000, -9999.000,1.00000,     0," => "   101,'2 ',  1089.478, -1276.592,  9999.000, -9999.000,1.03000,   110,",
    )
    sys = PFP.build_openapi_system(pm)
    @test PFP.get_value(_acbus(sys, 110), :bustype) == "PV"
    @test PFP.get_value(_acbus(sys, 110), :voltage_setpoint) == 1.03
    @test PFP.get_value(_acbus(sys, 104), :voltage_setpoint) == 1.02
    @test PFP.get_value(_acbus(sys, 101), :voltage_setpoint) == 1.0
    remote = Dict(
        PFP.get_value(g, :name) => PFP.get_value(g, :remote_regulated_bus) for
        g in PFP.get_components(sys, "ThermalStandard")
    )
    @test remote["generator-110-1"] == PFP.get_value(_acbus(sys, 104), :id)
    @test remote["generator-101-2"] == PFP.get_value(_acbus(sys, 110), :id)
end
