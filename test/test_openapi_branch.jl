"""Find the `TransformerCircuit`/`Line`/dc-line-shaped component of `type_name` whose
`:arc` connects pm bus numbers `from_number`/`to_number`. `add_arc!` is idempotent — it
only registers a new arc when the pair is not already known — so calling it here is a
side-effect-free lookup for an arc a reader already created."""
function _component_between(
    sys,
    type_name::AbstractString,
    from_number::Int,
    to_number::Int,
)
    reg = PFP.get_registry(sys)
    from_id = PFP.get_bus_id(reg, from_number)
    to_id = PFP.get_bus_id(reg, to_number)
    arc_id = PFP.add_arc!(sys, from_id, to_id)
    for c in PFP.get_components(sys, type_name)
        if PFP.get_value(c, :arc) == arc_id
            return c
        end
    end
    error("no $type_name between pm bus $from_number and $to_number")
end

function _transformer_circuit_between(sys, from_number::Int, to_number::Int)
    return _component_between(sys, "TransformerCircuit", from_number, to_number)
end

"""A single registered `ACBus` at pm bus `number`, for tests that exercise a `make_*!`/
`_make_transformer_circuit!` maker directly rather than through `build_openapi_system`."""
function _register_bus!(sys::PFP.OpenAPISystem, number::Int, name::AbstractString)
    reg = PFP.get_registry(sys)
    bus = PFP.stage(PFP.PC.ACBus)
    id = PFP.register_bus!(reg, number, name)
    PFP.set_value!(bus, :id, id)
    PFP.set_value!(bus, :number, number)
    PFP.set_value!(bus, :name, name)
    PFP.set_value!(bus, :available, true)
    PFP.set_value!(bus, :bustype, "PQ")
    PFP.set_value!(bus, :base_voltage, 100.0, "kV")
    PFP.set_value!(bus, :voltage_limits, (min = 0.9, max = 1.1), "pu")
    PFP.add_component!(sys, bus)
    return id
end

"""The `TwoWindingTransformer` whose `:circuit` matches `circuit`'s id."""
function _two_winding_transformer_for(sys, circuit)
    circuit_id = PFP.get_value(circuit, :id)
    for t in PFP.get_components(sys, "TwoWindingTransformer")
        if PFP.get_value(t, :circuit) == circuit_id
            return t
        end
    end
    error("no TwoWindingTransformer references circuit id=$circuit_id")
end

@testset "Line: r/x/b are pu-by-convention passthrough, ratings/flows are ×baseMVA" begin
    pm = fourteen_bus_pm_data()
    sys = PFP.build_openapi_system(pm)
    d = only(
        v for v in values(pm.data["branch"]) if
        v["f_bus"] == 102 && v["t_bus"] == 104,
    )
    @test !d["transformer"]

    line = _component_between(sys, "Line", 102, 104)
    @test PFP.get_value(line, :available)
    @test PFP.get_value(line, :r) == d["br_r"]
    @test PFP.get_value(line, :x) == d["br_x"]
    @test _matches_nt(PFP.get_value(line, :b), (from = d["b_fr"], to = d["b_to"]))
    @test PFP.get_value(line, :base_power) == 100.0
    @test PFP.get_value(line, :rating) ≈ d["rate_a"] * 100.0
    @test _matches_nt(
        PFP.get_value(line, :angle_limits),
        (min = d["angmin"], max = d["angmax"]),
    )
end

@testset "Line: rating is per-unit-on-own-base_power under COMPONENT_BASE" begin
    # NATURAL_UNITS stores rating = d["rate_a"] * base_power (own base_power, always the
    # system base for a Line -- see `_resolve_base_power`). COMPONENT_BASE divides that back
    # by the same base_power, so the document should carry PowerModels' raw per-unit
    # `rate_a` verbatim; r/x/b are pu-by-convention and untouched either way.
    pm = fourteen_bus_pm_data()
    sys = PFP.build_openapi_system(pm; power_units = "COMPONENT_BASE")
    d = only(
        v for v in values(pm.data["branch"]) if
        v["f_bus"] == 102 && v["t_bus"] == 104,
    )
    line = _component_between(sys, "Line", 102, 104)
    @test PFP.get_value(line, :r) == d["br_r"]
    @test PFP.get_value(line, :x) == d["br_x"]
    @test PFP.get_value(line, :base_power) == 100.0
    @test PFP.get_value(line, :rating) ≈ d["rate_a"]
end

@testset "TwoWindingTransformer + TransformerCircuit: r/x device-base passthrough, rating/flow ×sys_mbase" begin
    pm = fourteen_bus_pm_data()
    sys = PFP.build_openapi_system(pm)
    d = only(
        v for v in values(pm.data["branch"]) if
        v["f_bus"] == 109 && v["t_bus"] == 104,
    )
    @test d["transformer"]
    @test d["base_power"] == 100.0  # coincides with sys_mbase in this fixture

    circuit = _transformer_circuit_between(sys, 109, 104)
    @test PFP.get_value(circuit, :available)
    @test PFP.get_value(circuit, :parameter_units) == "COMPONENT_BASE"
    @test PFP.get_value(circuit, :r) == d["br_r"]
    @test PFP.get_value(circuit, :x) == d["br_x"]
    @test PFP.get_value(circuit, :tap) == d["tap"]
    @test PFP.get_value(circuit, :alpha) == d["shift"]
    @test PFP.get_value(circuit, :base_power) == d["base_power"]
    @test PFP.get_value(circuit, :base_voltage_primary) == d["base_voltage_from"]
    @test PFP.get_value(circuit, :base_voltage_secondary) == d["base_voltage_to"]
    # rating is per-unit-on-system-base in the raw pm dict (PowerModels' generic branch
    # correction), so it converts with sys_mbase; this fixture cannot distinguish the two
    # bases (base_power == sys_mbase) — the synthetic cases in
    # test_openapi_transformer_discriminators.jl do.
    @test PFP.get_value(circuit, :rating) ≈ d["rate_a"] * pm.data["baseMVA"]
    # COD1 = 0 => FIXED selects the tap band and the voltage band; the other three bands
    # stay absent. RMI1/RMA1/VMI1/VMA1 are the schema defaults, present verbatim.
    @test PFP.get_value(circuit, :control_objective) == "FIXED"
    @test _matches_nt(
        PFP.get_value(circuit, :tap_ratio_limits),
        (min = d["RMI1"], max = d["RMA1"]),
    )
    @test _matches_nt(
        PFP.get_value(circuit, :controlled_voltage_limits),
        (min = d["VMI1"], max = d["VMA1"]),
    )
    @test PFP.get_value(circuit, :phase_angle_limits) isa PFP.IC.Absent
    @test PFP.get_value(circuit, :controlled_reactive_power_flow_limits) isa PFP.IC.Absent
    @test PFP.get_value(circuit, :controlled_active_power_flow_limits) isa PFP.IC.Absent
    @test PFP.get_value(circuit, :number_of_tap_positions) == Int(d["NTP1"])

    transformer = _two_winding_transformer_for(sys, circuit)
    @test PFP.get_value(transformer, :admittance_units) == "COMPONENT_BASE"
    @test _matches_nt(
        PFP.get_value(transformer, :magnetizing_shunt),
        (real = d["g_fr"], imag = d["b_fr"]),
    )
end

@testset "TransformerCircuit: rating/flow are per-unit-on-own-base_power under COMPONENT_BASE, r/x/magnetizing_shunt untouched" begin
    # NATURAL_UNITS stores rating = d["rate_a"] * sys_mbase. COMPONENT_BASE divides that by
    # the circuit's own base_power, which equals sys_mbase in this fixture, so the document
    # carries PowerModels' raw per-unit `rate_a` verbatim. r/x/
    # magnetizing_shunt are always COMPONENT_BASE pu already (their own `parameter_units`/
    # `admittance_units` discriminators, independent of the run's power_units) and
    # must not move at all between the two documents.
    pm = fourteen_bus_pm_data()
    sys_natural = PFP.build_openapi_system(pm)
    sys_device = PFP.build_openapi_system(pm; power_units = "COMPONENT_BASE")
    d = only(
        v for v in values(pm.data["branch"]) if
        v["f_bus"] == 109 && v["t_bus"] == 104,
    )

    circuit = _transformer_circuit_between(sys_device, 109, 104)
    @test PFP.get_value(circuit, :r) == d["br_r"]
    @test PFP.get_value(circuit, :x) == d["br_x"]
    @test PFP.get_value(circuit, :base_power) == d["base_power"]
    @test PFP.get_value(circuit, :rating) ≈ d["rate_a"]

    transformer = _two_winding_transformer_for(sys_device, circuit)
    natural_circuit = _transformer_circuit_between(sys_natural, 109, 104)
    natural_transformer = _two_winding_transformer_for(sys_natural, natural_circuit)
    device_shunt = PFP.get_value(transformer, :magnetizing_shunt)
    natural_shunt = PFP.get_value(natural_transformer, :magnetizing_shunt)
    @test device_shunt.real == natural_shunt.real
    @test device_shunt.imag == natural_shunt.imag
end

@testset "ThreeWindingTransformer: three circuits, unbounded (zero) ratings become INFINITE_BOUND, no rating scaling" begin
    pm = fourteen_bus_pm_data()
    sys = PFP.build_openapi_system(pm)
    d = only(v for v in values(pm.data["3w_transformer"]) if v["bus_primary"] == 109)
    @test d["rating_primary"] == 0.0  # unbounded in the raw record

    transformer = only(
        t for t in PFP.get_components(sys, "ThreeWindingTransformer") if
        PFP.get_value(
            _component_between(sys, "TransformerCircuit", d["bus_primary"], d["star_bus"]),
            :id,
        ) == PFP.get_value(t, :primary_circuit)
    )
    primary = _component_between(sys, "TransformerCircuit", d["bus_primary"], d["star_bus"])
    secondary =
        _component_between(sys, "TransformerCircuit", d["bus_secondary"], d["star_bus"])
    tertiary =
        _component_between(sys, "TransformerCircuit", d["bus_tertiary"], d["star_bus"])

    # rating_primary/secondary/tertiary are ALREADY natural MVA in the pm dict (a custom,
    # non-PM-native section psse.jl populates directly from RATA1/RATB1/RATC1) — the
    # unbounded (zero) sentinel is used AS-IS, not multiplied by any base.
    @test PFP.get_value(primary, :rating) == PFP.INFINITE_BOUND
    @test PFP.get_value(secondary, :rating) == PFP.INFINITE_BOUND
    @test PFP.get_value(tertiary, :rating) == PFP.INFINITE_BOUND

    @test PFP.get_value(primary, :r) == d["r_primary"]
    @test PFP.get_value(primary, :base_power) == d["base_power_12"]
    @test PFP.get_value(primary, :base_voltage_primary) == d["base_voltage_primary"]
    @test PFP.get_value(primary, :base_voltage_secondary) == d["base_voltage_primary"]
    @test PFP.get_value(secondary, :base_voltage_primary) == d["base_voltage_secondary"]
    @test PFP.get_value(tertiary, :base_voltage_primary) == d["base_voltage_tertiary"]

    @test PFP.get_value(transformer, :star_bus) ==
          PFP.get_bus_id(PFP.get_registry(sys), d["star_bus"])
    @test PFP.get_value(transformer, :parameter_units) == "COMPONENT_BASE"
    @test PFP.get_value(transformer, :r_12) == d["r_12"]
    @test PFP.get_value(transformer, :base_power_12) == d["base_power_12"]
    @test PFP.get_value(transformer, :admittance_units) == "COMPONENT_BASE"
    @test _matches_nt(
        PFP.get_value(transformer, :magnetizing_shunt),
        (real = d["g"], imag = d["b"]),
    )
end

@testset "matpower: tap!=1/shift!=0 detects a TwoWindingTransformer; base_power always equals sys_mbase" begin
    pm = PFP.PowerModelsData(joinpath(MATPOWER_DIR, "case5.m"))
    sys = PFP.build_openapi_system(pm)
    d5 = pm.data["branch"][5]
    @test d5["transformer"] && d5["tap"] == 1.05

    circuit = _transformer_circuit_between(sys, d5["f_bus"], d5["t_bus"])
    @test PFP.get_value(circuit, :tap) == 1.05
    @test PFP.get_value(circuit, :base_power) == pm.data["baseMVA"]
    # A matpower Line: branch 4 has tap=1.0, shift=0.0, transformer=false.
    d4 = pm.data["branch"][4]
    @test !d4["transformer"] && d4["tap"] == 1.0 && d4["shift"] == 0.0
    line = _component_between(sys, "Line", d4["f_bus"], d4["t_bus"])
    @test PFP.get_value(line, :r) == d4["br_r"]
    @test length(PFP.get_components(sys, "TwoWindingTransformer")) == 2
    @test length(PFP.get_components(sys, "Line")) == 5
end

@testset "zero-impedance branch becomes a DiscreteControlledACBranch of type SWITCH" begin
    data = fourteen_bus_pm_data().data
    d = first(values(data["branch"]))
    zero_z = merge(
        Dict{String, Any}(k => v for (k, v) in d),
        Dict{String, Any}(
            "br_r" => 0.0, "br_x" => 0.0, "transformer" => false, "f_bus" => d["f_bus"],
            "t_bus" => d["t_bus"], "index" => 999, "name" => "zero_z_test",
        ),
    )
    synthetic = deepcopy(data)
    synthetic["branch"] = Dict{String, Any}("999" => zero_z)
    delete!(synthetic, "3w_transformer")
    delete!(synthetic, "dcline")
    delete!(synthetic, "vscline")
    delete!(synthetic, "interarea_transfer")
    delete!(synthetic, "shunt")
    delete!(synthetic, "switched_shunt")
    delete!(synthetic, "facts")

    sys = PFP.OpenAPISystem(Float64(synthetic["baseMVA"]))
    PFP.read_loadzones!(sys, synthetic)
    rec = PFP.RecordedOutputs(synthetic["source_type"])
    PFP.read_bus!(sys, rec, synthetic)
    Test.@test_logs (:warn, r"zero impedance") PFP.read_branches!(sys, rec, synthetic)

    @test isempty(PFP.get_components(sys, "Line"))
    switch = only(PFP.get_components(sys, "DiscreteControlledACBranch"))
    @test PFP.get_value(switch, :discrete_branch_type) == "SWITCH"
    @test PFP.get_value(switch, :branch_status) ==
          (PFP.get_value(switch, :available) ? "CLOSED" : "OPEN")
end

@testset "zero-impedance TRANSFORMER stays a transformer, not a switch" begin
    # The zero-impedance shortcut above must not fire on a TRANSFORMER record: a
    # transformer with R1-2 = X1-2 = 0 is still a transformer, and misrouting it to
    # `make_switch_from_zero_impedance_branch!` also slips past the `transformer=true but
    # detected as a Line` guard, which only checks for `:line`. Port of
    # PowerSystems.jl 00003f06d.
    data = fourteen_bus_pm_data().data
    d = first(v for v in values(data["branch"]) if v["transformer"])
    @test PFP._branch_type_psse(d, "as_parsed") == :transformer

    zero_z = merge(
        Dict{String, Any}(k => v for (k, v) in d),
        Dict{String, Any}("br_r" => 0.0, "br_x" => 0.0, "index" => 998),
    )
    @test PFP._branch_type_psse(zero_z, "zero_z_transformer") == :transformer

    synthetic = deepcopy(data)
    synthetic["branch"] = Dict{String, Any}("998" => zero_z)
    for key in
        ("3w_transformer", "dcline", "vscline", "interarea_transfer", "shunt",
        "switched_shunt", "facts")
        delete!(synthetic, key)
    end

    sys = PFP.OpenAPISystem(Float64(synthetic["baseMVA"]))
    PFP.read_loadzones!(sys, synthetic)
    rec = PFP.RecordedOutputs(synthetic["source_type"])
    PFP.read_bus!(sys, rec, synthetic)
    PFP.read_branches!(sys, rec, synthetic)

    @test isempty(PFP.get_components(sys, "DiscreteControlledACBranch"))
    circuit = only(PFP.get_components(sys, "TransformerCircuit"))
    @test PFP.get_value(circuit, :r) == 0.0
    @test PFP.get_value(circuit, :x) == 0.0
    @test !isnothing(_two_winding_transformer_for(sys, circuit))
end

function _control_test_circuit(d::Dict; power_units = "COMPONENT_BASE")
    sys = PFP.OpenAPISystem(100.0; power_units = power_units)
    reg = PFP.get_registry(sys)
    from_id = _register_bus!(sys, 1, "b1")
    to_id = _register_bus!(sys, 2, "b2")
    merged = merge(Dict{String, Any}("tap" => 1.0, "shift" => 0.0), d)
    PFP._make_transformer_circuit!(
        sys, reg, merged, from_id, to_id, "test_xfmr";
        tap_key = "tap", angle_key = "shift", control_suffix = 1, available = true,
        r = 0.01, x = 0.05, rating = 100.0, rating_b = nothing, rating_c = nothing,
        base_power = 50.0, base_voltage_primary = 100.0, base_voltage_secondary = 100.0,
    )
    PFP.apply_device_base_conversion!(sys)
    return only(PFP.get_components(sys, "TransformerCircuit"))
end

const _BAND_FIELDS = (
    :tap_ratio_limits, :phase_angle_limits, :controlled_voltage_limits,
    :controlled_reactive_power_flow_limits, :controlled_active_power_flow_limits,
)
_absent_bands(circuit) =
    Tuple(f for f in _BAND_FIELDS if PFP.get_value(circuit, f) isa PFP.IC.Absent)

function _band_values(band)
    if band isa PFP.IC.Absent
        return nothing
    end
    return (min = PFP.get_value(band, :min), max = PFP.get_value(band, :max))
end

"""Every control field of a circuit as plain values, so two circuits compare with `==`."""
function _control_snapshot(circuit)
    return (
        control_objective = PFP.get_value(circuit, :control_objective),
        regulated_bus = PFP.get_value(circuit, :regulated_bus),
        regulated_bus_orientation = PFP.get_value(circuit, :regulated_bus_orientation),
        number_of_tap_positions = PFP.get_value(circuit, :number_of_tap_positions),
        bands = Tuple(_band_values(PFP.get_value(circuit, f)) for f in _BAND_FIELDS),
    )
end

_disabled_control_warning(record::AbstractString, suffix::Int) =
    "Transformer $record winding $suffix has voltage control enabled (COD$suffix = 1) " *
    "but CONT$suffix = 0 names no controlled bus; reading it as disabled (COD$suffix = -1)"

@testset "TransformerCircuit: voltage control with no controlled bus reads as disabled" begin
    bands = Dict{String, Any}(
        "RMI1" => 0.95, "RMA1" => 1.05, "VMI1" => 0.98, "VMA1" => 1.02, "NTP1" => 17,
    )
    disabled = _control_snapshot(
        @test_logs min_level = Logging.Warn _control_test_circuit(
            merge(bands, Dict{String, Any}("COD1" => -1, "CONT1" => 0)),
        )
    )
    @test disabled.control_objective == "VOLTAGE_DISABLED"
    @test isnothing(disabled.regulated_bus)
    @test disabled.regulated_bus_orientation == "UNDEFINED"
    @test disabled.bands ==
          ((min = 0.95, max = 1.05), nothing, (min = 0.98, max = 1.02), nothing, nothing)
    for enabled in
        (Dict{String, Any}("COD1" => 1, "CONT1" => 0), Dict{String, Any}("COD1" => 1))
        circuit = @test_logs (:warn, _disabled_control_warning("test_xfmr", 1)) min_level =
            Logging.Warn _control_test_circuit(merge(bands, enabled))
        @test _control_snapshot(circuit) == disabled
    end
    regulating = @test_logs min_level = Logging.Warn _control_test_circuit(
        Dict{String, Any}("COD1" => 1, "CONT1" => 2),
    )
    @test PFP.get_value(regulating, :control_objective) == "VOLTAGE"
    @test !isnothing(PFP.get_value(regulating, :regulated_bus))
end

"""The 14-bus fixture with `COD = cod` and `CONT = 0` on every transformer winding: three
two-winding transformers and two three-winding ones, nine windings in all."""
function _fourteen_bus_with_cod(cod::Int)
    pm = fourteen_bus_pm_data()
    for d in values(pm.data["branch"])
        if d["transformer"]
            d["COD1"] = cod
            d["CONT1"] = 0
        end
    end
    for d in values(pm.data["3w_transformer"]), suffix in 1:3
        d["COD$suffix"] = cod
        d["CONT$suffix"] = 0
    end
    return pm
end

@testset "build: every winding with COD = 1 and CONT = 0 warns and builds as COD = -1" begin
    two_winding = ("BUS 109-BUS 104-i_1", "BUS 106-BUS 105-i_1", "BUS 110-BUS 109-i_1")
    three_winding = ("BUS 109-BUS 104-BUS 107-i_1", "BUS 113-BUS 110-BUS 114-i_1")
    windings = vcat(
        [(name, 1) for name in two_winding],
        [(name, suffix) for name in three_winding for suffix in 1:3],
    )
    warnings = ((:warn, _disabled_control_warning(w...)) for w in windings)
    enabled_pm, disabled_pm = _fourteen_bus_with_cod(1), _fourteen_bus_with_cod(-1)
    enabled = @test_logs(
        warnings...,
        min_level = Logging.Warn,
        PFP.build_openapi_system(enabled_pm),
    )
    disabled = @test_logs min_level = Logging.Warn PFP.build_openapi_system(disabled_pm)
    by_id(sys) =
        sort(PFP.get_components(sys, "TransformerCircuit"); by = c -> PFP.get_value(c, :id))
    @test length(by_id(enabled)) == 9
    for (e, d) in zip(by_id(enabled), by_id(disabled))
        @test PFP.get_value(e, :arc) == PFP.get_value(d, :arc)
        @test _control_snapshot(e).control_objective == "VOLTAGE_DISABLED"
        @test _control_snapshot(e) == _control_snapshot(d)
    end
end

@testset "build: one warning for each winding with COD = 1 and CONT = 0, none for the others" begin
    pm = _fourteen_bus_with_cod(-1)
    two_winding(f_bus, t_bus) = only(
        d for d in values(pm.data["branch"]) if
        d["transformer"] && (d["f_bus"], d["t_bus"]) == (f_bus, t_bus)
    )
    three_winding(primary) = only(
        d for d in values(pm.data["3w_transformer"]) if d["bus_primary"] == primary
    )
    two_winding(106, 105)["COD1"] = 1
    three_winding(109)["COD2"] = 1
    regulating = two_winding(109, 104)
    regulating["COD1"] = 1
    regulating["CONT1"] = 104
    warnings = (
        (:warn, _disabled_control_warning("BUS 106-BUS 105-i_1", 1)),
        (:warn, _disabled_control_warning("BUS 109-BUS 104-BUS 107-i_1", 2)),
    )
    @test_logs(warnings..., min_level = Logging.Warn, PFP.build_openapi_system(pm))
end

function _three_winding_circuit(sys, name::AbstractString, suffix::Int)
    field = (:primary_circuit, :secondary_circuit, :tertiary_circuit)[suffix]
    transformer = only(
        t for t in PFP.get_components(sys, "ThreeWindingTransformer") if
        PFP.get_value(t, :name) == name
    )
    circuit_id = PFP.get_value(transformer, field)
    return only(
        c for c in PFP.get_components(sys, "TransformerCircuit") if
        PFP.get_value(c, :id) == circuit_id
    )
end

@testset "PSS/E three-winding fixtures: COD = 1 with CONT = 0 builds as COD = -1 on windings 1, 2 and 3" begin
    fixtures = (
        "case10_voltage_winding_correction.raw" => [
            ("1", "BUS 102-BUS 104-BUS 103-i_1", 1),
            ("2", "BUS 104-BUS 109-BUS 111-i_1", 1),
            ("3", "BUS 108-BUS 110-BUS 109-i_1", 3),
        ],
        "case14_tap_correction.raw" => [("1", "BUS 109-BUS 104-BUS 107-i_1", 2)],
    )
    for (file, windings) in fixtures
        pm = PFP.PowerModelsData(joinpath(PSSE_RAW_DIR, file))
        stated_disabled = deepcopy(pm)
        for (key, _, suffix) in windings
            d = pm.data["3w_transformer"][key]
            @test (d["COD$suffix"], d["CONT$suffix"]) == (1, 0)
            stated_disabled.data["3w_transformer"][key]["COD$suffix"] = -1
        end
        warnings = (
            (:warn, _disabled_control_warning(name, suffix)) for
            (_, name, suffix) in windings
        )
        sys =
            @test_logs(warnings..., min_level = Logging.Warn, PFP.build_openapi_system(pm))
        disabled = @test_logs min_level = Logging.Warn PFP.build_openapi_system(
            stated_disabled,
        )
        for (_, name, suffix) in windings
            circuit = _three_winding_circuit(sys, name, suffix)
            @test PFP.get_value(circuit, :control_objective) == "VOLTAGE_DISABLED"
            @test isnothing(PFP.get_value(circuit, :regulated_bus))
            @test PFP.get_value(circuit, :regulated_bus_orientation) == "UNDEFINED"
            @test _control_snapshot(circuit) ==
                  _control_snapshot(_three_winding_circuit(disabled, name, suffix))
        end
    end
end

@testset "TransformerCircuit power-flow target band converts by the circuit's own base under COMPONENT_BASE" begin
    # COD1 = 3 (ACTIVE_POWER_FLOW) selects the angle band, written in radians, and the
    # MW band. The MW band is a power field on the circuit base (50 MVA here, not the
    # 100 MVA system base), so under COMPONENT_BASE it divides like `rating`
    # does: 50/50 = 1.0, 150/50 = 3.0. Under the old single polymorphic field this band
    # was never converted; the split is what lets it carry a unit of its own.
    circuit = _control_test_circuit(
        Dict{String, Any}(
            "COD1" => 3, "RMI1" => -10.0, "RMA1" => 10.0, "VMI1" => 50.0,
            "VMA1" => 150.0,
        ),
    )
    @test PFP.get_value(circuit, :control_objective) == "ACTIVE_POWER_FLOW"
    @test PFP.get_value(circuit, :phase_angle_limits).min ≈ deg2rad(-10.0)
    @test PFP.get_value(circuit, :phase_angle_limits).max ≈ deg2rad(10.0)
    @test PFP.get_value(circuit, :controlled_active_power_flow_limits).min == 1.0
    @test PFP.get_value(circuit, :controlled_active_power_flow_limits).max == 3.0
    @test _absent_bands(circuit) ==
          (
        :tap_ratio_limits,
        :controlled_voltage_limits,
        :controlled_reactive_power_flow_limits,
    )
    @test PFP.get_value(circuit, :base_power) == 50.0
end

@testset "TwoWindingTransformer: a fixture with duplicate PSS/E records builds one circuit" begin
    # The PSS/E reader drops the duplicate 201-202 record (see test_parse_psse.jl), so the
    # build sees one transformer per identity and the registry's own guard never fires.
    file = joinpath(@__DIR__, "fixtures", "synthetic_v35_duplicate_transformer_names.raw")
    sys = PFP.build_openapi_system(PFP.PowerModelsData(file))
    names = sort([
        PFP.get_value(t, :name) for t in PFP.get_components(sys, "TwoWindingTransformer")
    ])
    @test names == ["TAP_201-LOW_202-i_1", "TAP_203-LOW_204-i_1"]
    @test length(PFP.get_components(sys, "TransformerCircuit")) == 2
    kept = _transformer_circuit_between(sys, 201, 202)
    @test PFP.get_value(kept, :x) == 0.05
    @test PFP.get_value(kept, :rating) == 40.0
    @test length(PFP.get_components(sys, "Line")) == 2
end

@testset "TransformerCircuit bands follow the presence flags: defaults only where 0.9-1.1 is a real default" begin
    # No COD at all: no control block, every band absent (no invented limits).
    uncontrolled = _control_test_circuit(Dict{String, Any}())
    @test PFP.get_value(uncontrolled, :control_objective) == "UNDEFINED"
    @test _absent_bands(uncontrolled) == _BAND_FIELDS

    # COD1 = 2 with the target columns omitted: the 0.9/1.1 the pti layer substituted is a
    # voltage default, so the MVAr band stays absent rather than carrying it (B1).
    q_omitted = _control_test_circuit(
        Dict{String, Any}(
            "COD1" => 2, "RMI1" => 0.9, "RMA1" => 1.1, "VMI1" => 0.9, "VMA1" => 1.1,
            "RM_PRESENT1" => false, "VM_PRESENT1" => false,
        ),
    )
    @test _matches_nt(PFP.get_value(q_omitted, :tap_ratio_limits), (min = 0.9, max = 1.1))
    @test :controlled_reactive_power_flow_limits in _absent_bands(q_omitted)

    # COD1 = 1 with the target columns omitted: 0.9/1.1 is the right voltage default.
    v_omitted = _control_test_circuit(
        Dict{String, Any}(
            "COD1" => 1, "CONT1" => 2, "RMI1" => 0.9, "RMA1" => 1.1, "VMI1" => 0.9,
            "VMA1" => 1.1, "RM_PRESENT1" => false, "VM_PRESENT1" => false,
        ),
    )
    @test _matches_nt(
        PFP.get_value(v_omitted, :controlled_voltage_limits),
        (min = 0.9, max = 1.1),
    )
    @test _matches_nt(PFP.get_value(v_omitted, :tap_ratio_limits), (min = 0.9, max = 1.1))

    # COD1 = 3 with the actuator columns omitted: 0.9/1.1 degrees is not an angle band.
    angle_omitted = _control_test_circuit(
        Dict{String, Any}(
            "COD1" => 3, "RMI1" => 0.9, "RMA1" => 1.1, "VMI1" => -20.0, "VMA1" => 20.0,
            "RM_PRESENT1" => false, "VM_PRESENT1" => true,
        ),
    )
    @test :phase_angle_limits in _absent_bands(angle_omitted)
    @test PFP.get_value(angle_omitted, :controlled_active_power_flow_limits).max == 0.4

    # A stated band under COD1 = 2 is written in MVAr and converts on the circuit base.
    q_stated = _control_test_circuit(
        Dict{String, Any}(
            "COD1" => 2, "RMI1" => 0.95, "RMA1" => 1.05, "VMI1" => -25.0, "VMA1" =>
                25.0,
        ),
    )
    @test _matches_nt(
        PFP.get_value(q_stated, :controlled_reactive_power_flow_limits),
        (min = -0.5, max = 0.5),
    )
    @test _absent_bands(q_stated) ==
          (
        :phase_angle_limits,
        :controlled_voltage_limits,
        :controlled_active_power_flow_limits,
    )
end

@testset "a PSS/E branch with R = 0, X < 0 and no charging becomes a SeriesCompensator" begin
    raw = read(joinpath(@__DIR__, "modified_14bus_system.raw"), String)
    record = "   107,   108,'1 ', 7.98000E-3, 5.01000E-2,   0.00056,"
    @test occursin(record, raw)
    for (charging, type_name) in
        (("   0.00000,", "SeriesCompensator"), ("   0.00056,", "Line"))
        path = joinpath(mktempdir(), "compensated.raw")
        write(
            path,
            replace(raw, record => "   107,   108,'1 ', 0.00000E+0,-2.00000E-2,$charging"),
        )
        sys = if type_name == "Line"
            Test.@test_logs (:warn, r"represented as a Line with negative reactance") match_mode =
                :any PFP.build_openapi_system(PFP.PowerModelsData(path))
        else
            PFP.build_openapi_system(PFP.PowerModelsData(path))
        end
        branch = _component_between(sys, type_name, 107, 108)
        @test PFP.get_value(branch, :x) == -0.02
        if type_name == "SeriesCompensator"
            @test PFP.get_value(branch, :bypassed) === false
            @test PFP.get_value(branch, :parameter_units) == "COMPONENT_BASE"
            @test PFP.get_value(branch, :r) == 0.0
            @test_throws ErrorException _component_between(sys, "Line", 107, 108)
        else
            @test PFP.get_value(branch, :b).from + PFP.get_value(branch, :b).to ≈ 0.00056
            @test isempty(PFP.get_components(sys, "SeriesCompensator"))
        end
    end
end

# The 14-bus fixture's 107-108 line, with R negated, RATEB/RATEC set and GI non-zero so
# both line-charging ends carry an admittance. The from end sees GI + j B/2, the to end
# j B/2.
const NEGATIVE_R_RECORD = "   107,   108,'1 ', 7.98000E-3, 5.01000E-2,   0.00056,    0.00,    0.00,    0.00,  0.00000,"
const NEGATIVE_R_FROM_Y = (real = 0.001 * 100.0, imag = 0.00056 / 2 * 100.0)
const NEGATIVE_R_TO_Y = (real = 0.0, imag = 0.00056 / 2 * 100.0)

function _negative_r_raw(rate_a::AbstractString)
    raw = read_fixture(FOURTEEN_BUS_FIXTURE)
    @test occursin(NEGATIVE_R_RECORD, raw)
    return replace(
        raw,
        NEGATIVE_R_RECORD => "   107,   108,'1 ',-7.98000E-3, 5.01000E-2,   0.00056,$rate_a  300.00,  350.00,  0.00100,",
    )
end

function _write_negative_r_raw(rate_a::AbstractString)
    path = joinpath(mktempdir(), "negative_r.raw")
    write(path, _negative_r_raw(rate_a))
    return path
end

function _charging_shunt(sys, branch_name::AbstractString, end_label::AbstractString)
    return only(
        c for c in PFP.get_components(sys, "FixedAdmittance") if
        PFP.get_value(c, :name) == "$branch_name-$end_label-charging"
    )
end

@testset "a branch with R < 0 becomes a GenericArcImpedance with charging shunts" begin
    # `correct_thermal_limits!` replaces a zero RATEA with an impedance-derived rating, so
    # a flow limit is present either way; only its value differs.
    for (rate_a, expected_limit) in
        (("    0.00,", :impedance_derived), ("  250.00,", 250.0))
        path = _write_negative_r_raw(rate_a)
        sys = Test.@test_logs (
            :warn,
            r"negative resistance.*split into FixedAdmittance .*-from-charging, .*-to-charging",
        ) match_mode = :any PFP.build_openapi_system(PFP.PowerModelsData(path))
        branch = _component_between(sys, "GenericArcImpedance", 107, 108)
        name = PFP.get_value(branch, :name)
        @test endswith(name, "-i_1")
        @test PFP.get_value(branch, :available)
        @test PFP.get_value(branch, :r) == -0.00798
        @test PFP.get_value(branch, :x) == 0.0501
        @test PFP.get_value(branch, :base_power) == 100.0
        limit = PFP.get_value(branch, :operational_flow_limit)
        if expected_limit == :impedance_derived
            @test limit.from_to_max > 0.0
            @test _matches_nt(
                limit,
                (from_to_min = 0.0, to_from_min = 0.0, to_from_max = limit.from_to_max),
            )
        else
            @test _matches_nt(
                limit,
                (from_to_min = 0.0, from_to_max = expected_limit,
                    to_from_min = 0.0, to_from_max = expected_limit),
            )
        end
        # rate_b/rate_c have no field on the type and are kept in ext, in MVA, beside the
        # branch's own LEN.
        ext = PFP.get_ext(sys, PFP.get_value(branch, :id))
        @test ext["rate_b"] == 300.0
        @test ext["rate_c"] == 350.0
        @test ext["LEN"] == 0.0
        @test_throws ErrorException _component_between(sys, "Line", 107, 108)

        # The line charging lands on one FixedAdmittance per end bus, scaled to MVAr the way
        # the fixed-shunt reader does, and names its source branch.
        reg = PFP.get_registry(sys)
        for (end_label, bus_number, y) in
            (("from", 107, NEGATIVE_R_FROM_Y), ("to", 108, NEGATIVE_R_TO_Y))
            shunt = _charging_shunt(sys, name, end_label)
            @test PFP.get_value(shunt, :available)
            @test PFP.get_value(shunt, :bus) == PFP.get_bus_id(reg, bus_number)
            @test PFP.get_value(shunt, :admittance_units) == "COMPONENT_MVAR"
            @test PFP.get_value(shunt, :base_power) == 100.0
            @test _matches_nt(PFP.get_value(shunt, :y), y)
            @test PFP.get_ext(sys, PFP.get_value(shunt, :id)) ==
                  Dict{String, Any}("source_branch" => name)
        end
        @test isfile(PFP.to_json(sys, joinpath(mktempdir(), "negative_r.json")))
    end
end

@testset "a GenericArcImpedance with an uncorrected zero RATEA has no flow limit" begin
    path = _write_negative_r_raw("    0.00,")
    sys =
        Test.@test_logs (:warn, r"negative resistance") match_mode = :any PFP.build_openapi_system(
            PFP.PowerModelsData(path; correct_branch_rating = false),
        )
    branch = _component_between(sys, "GenericArcImpedance", 107, 108)
    @test PFP.get_value(branch, :operational_flow_limit) isa PFP.IC.Absent
end

@testset "SeriesCompensator and GenericArcImpedance build under COMPONENT_BASE" begin
    # SeriesCompensator carries `parameter_units`-discriminated r/x, which the COMPONENT_BASE
    # pass must leave alone. GenericArcImpedance r/x are per unit only. Their power fields
    # rescale onto the system base.
    raw = _negative_r_raw("  250.00,")
    record = "   109,   401,'1 ', 1.23000E-3, 7.10000E-3,   0.00340,    0.00,"
    @test occursin(record, raw)
    path = joinpath(mktempdir(), "component_base.raw")
    write(
        path,
        replace(
            raw,
            record => "   109,   401,'1 ', 0.00000E+0,-7.10000E-3,   0.00000,  150.00,",
        ),
    )
    sys =
        Test.@test_logs (:warn, r"negative resistance") match_mode = :any PFP.build_openapi_system(
            PFP.PowerModelsData(path); power_units = "COMPONENT_BASE",
        )
    arc = _component_between(sys, "GenericArcImpedance", 107, 108)
    @test PFP.get_value(arc, :power_units) == "COMPONENT_BASE"
    @test PFP.get_value(arc, :r) == -0.00798
    @test PFP.get_value(arc, :x) == 0.0501
    @test _matches_nt(
        PFP.get_value(arc, :operational_flow_limit),
        (from_to_min = 0.0, from_to_max = 2.5, to_from_min = 0.0, to_from_max = 2.5),
    )
    compensator = _component_between(sys, "SeriesCompensator", 109, 401)
    @test PFP.get_value(compensator, :power_units) == "COMPONENT_BASE"
    @test PFP.get_value(compensator, :r) == 0.0
    @test PFP.get_value(compensator, :x) == -0.0071
    @test PFP.get_value(compensator, :rating) ≈ 1.5
end

@testset "make_generic_arc_impedance! leaves the flow limit unset without a rating" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    _register_bus!(sys, 1, "b1")
    _register_bus!(sys, 2, "b2")
    # Only the to end carries charging, so only one shunt is built; a rate_b of 1.5 (pu)
    # lands in ext as MVA beside the branch's own ext.
    d = Dict{String, Any}(
        "br_r" => -0.02, "br_x" => 0.1, "br_status" => 1, "pf" => 0.5, "qf" => -0.1,
        "g_fr" => 0.0, "b_fr" => 0.0, "g_to" => 0.0, "b_to" => 0.004, "rate_b" => 1.5,
        "ext" => Dict{String, Any}("LEN" => 3.0),
    )
    Test.@test_logs (:warn, r"split into FixedAdmittance g1-to-charging\.$") PFP.make_generic_arc_impedance!(
        sys, PFP.RecordedOutputs("matpower"), reg, "g1", d, PFP.get_bus_id(reg, 1),
        PFP.get_bus_id(reg, 2), false, false,
        100.0)
    branch = only(PFP.get_components(sys, "GenericArcImpedance"))
    @test PFP.get_value(branch, :operational_flow_limit) isa PFP.IC.Absent
    @test PFP.get_value(branch, :r) == -0.02
    @test PFP.get_value(branch, :x) == 0.1
    @test PFP.get_value(branch, :available)
    @test PFP.get_ext(sys, PFP.get_value(branch, :id)) ==
          Dict{String, Any}("LEN" => 3.0, "rate_b" => 150.0)
    shunt = only(PFP.get_components(sys, "FixedAdmittance"))
    @test PFP.get_value(shunt, :name) == "g1-to-charging"
    @test PFP.get_value(shunt, :bus) == PFP.get_bus_id(reg, 2)
    @test _matches_nt(PFP.get_value(shunt, :y), (real = 0.0, imag = 0.4))
end

@testset "make_generic_arc_impedance! skips the shunts of an uncharged branch and follows isolation" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    _register_bus!(sys, 1, "b1")
    _register_bus!(sys, 2, "b2")
    d = Dict{String, Any}(
        "br_r" => -0.02, "br_x" => 0.1, "br_status" => 1,
        "g_fr" => 0.0, "b_fr" => 0.0, "g_to" => 0.0, "b_to" => 0.0,
    )
    Test.@test_logs (:warn, r"angle limits are dropped\.$") PFP.make_generic_arc_impedance!(
        sys, PFP.RecordedOutputs("matpower"), reg, "g1", d, PFP.get_bus_id(reg, 1),
        PFP.get_bus_id(reg, 2), false, false,
        100.0)
    @test isempty(PFP.get_components(sys, "FixedAdmittance"))
    @test isempty(
        PFP.get_ext(
            sys,
            PFP.get_value(
                only(PFP.get_components(sys, "GenericArcImpedance")), :id),
        ),
    )

    # An integer rating from JSON input is scaled like a float. With the to bus isolated
    # the branch is out of service, so neither end's charging is energized.
    charged = merge(d, Dict("b_fr" => 0.001, "b_to" => 0.002, "rate_a" => 2))
    Test.@test_logs (:warn, r"negative resistance") PFP.make_generic_arc_impedance!(
        sys, PFP.RecordedOutputs("matpower"), reg, "g2", charged, PFP.get_bus_id(reg, 1),
        PFP.get_bus_id(reg, 2), false,
        true, 100.0)
    branch = only(
        c for c in PFP.get_components(sys, "GenericArcImpedance") if
        PFP.get_value(c, :name) == "g2"
    )
    @test !PFP.get_value(branch, :available)
    @test _matches_nt(
        PFP.get_value(branch, :operational_flow_limit),
        (from_to_min = 0.0, from_to_max = 200.0, to_from_min = 0.0, to_from_max = 200.0),
    )
    @test !PFP.get_value(_charging_shunt(sys, "g2", "from"), :available)
    @test !PFP.get_value(_charging_shunt(sys, "g2", "to"), :available)
end

@testset "_branch_type_psse and _branch_type_matpower route R < 0 to a GenericArcImpedance" begin
    d = Dict{String, Any}(
        "transformer" => false,
        "br_r" => -0.01,
        "br_x" => 0.05,
        "tap" => 1.0,
        "shift" => 0.0,
        "b_fr" => 0.0,
        "b_to" => 0.0,
        "g_fr" => 0.0,
        "g_to" => 0.0,
    )
    @test PFP._branch_type_psse(d, "negative_r") == :generic_arc_impedance
    @test PFP._branch_type_matpower(d) == :generic_arc_impedance
    # A transformer keeps its type whatever the sign of R.
    @test PFP._branch_type_psse(merge(d, Dict("transformer" => true)), "xfmr") ==
          :transformer
    @test PFP._branch_type_matpower(merge(d, Dict("tap" => 1.05))) == :transformer
    @test PFP._branch_type_psse(merge(d, Dict("br_r" => 0.01)), "lossy") == :line
end

@testset "_branch_type_psse: only R = 0, X < 0 and no charging is a series compensator" begin
    d = Dict{String, Any}(
        "transformer" => false,
        "br_r" => 0.0,
        "br_x" => -0.02,
        "tap" => 1.0,
        "b_fr" => 0.0,
        "b_to" => 0.0,
        "g_fr" => 0.0,
        "g_to" => 0.0,
    )
    @test PFP._branch_type_psse(d, "capacitor") == :series_compensator
    @test PFP._branch_type_psse(merge(d, Dict("br_r" => 0.01)), "lossy") == :line
    @test (@test_logs (:warn, r"negative reactance") PFP._branch_type_psse(
        merge(d, Dict("b_fr" => 0.001)), "charged")) == :line
end

@testset "Line: the PSS/E branch NAME reaches the component's ext" begin
    file = joinpath(@__DIR__, "fixtures", "synthetic_v35_node_breaker.raw")
    sys = PFP.build_openapi_system(PFP.PowerModelsData(file))
    names = sort([
        strip(PFP.get_ext(sys, PFP.get_value(c, :id))["psse_name"]) for
        c in PFP.get_components(sys, "Line")
    ])
    @test names == ["BRANCH_2_1", "BRANCH_2_3"]
end
