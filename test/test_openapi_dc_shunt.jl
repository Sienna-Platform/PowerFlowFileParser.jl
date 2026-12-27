@testset "TwoTerminalLCCLine: PSS/E-native fields, impedances back to ohms, native pf ×baseMVA" begin
    pm = fourteen_bus_pm_data()
    sys = PFP.build_openapi_system(pm)
    d = only(values(pm.data["dcline"]))
    line = only(PFP.get_components(sys, "TwoTerminalLCCLine"))

    @test PFP.get_value(line, :available) == d["available"]
    @test PFP.get_value(line, :r) == d["r"]
    @test PFP.get_value(line, :rating) == abs(d["transfer_setpoint"])
    # MDC=1: POWER holds the MW schedule; the current schedule stays absent.
    @test d["control_mode"] == "POWER"
    @test PFP.get_value(line, :control_mode) == "POWER"
    @test PFP.get_value(line, :power_transfer_setpoint) == d["transfer_setpoint"]
    @test PFP.get_value(line, :current_transfer_setpoint) === PFP.ABSENT
    @test PFP.get_value(line, :scheduled_dc_voltage) == d["scheduled_dc_voltage"]
    @test PFP.get_value(line, :rectifier_bridges) == Int(d["rectifier_bridges"])
    @test _matches_nt(
        PFP.get_value(line, :rectifier_delay_angle_limits),
        d["rectifier_delay_angle_limits"],
    )
    @test PFP.get_value(line, :rectifier_rc) == d["rectifier_rc"]
    @test PFP.get_value(line, :inverter_xc) == d["inverter_xc"]
    @test PFP.get_value(line, :rectifier_base_voltage) == d["rectifier_base_voltage"]
    @test _matches_nt(
        PFP.get_value(line, :inverter_extinction_angle_limits),
        d["inverter_extinction_angle_limits"],
    )
    @test _matches_nt(PFP.get_value(line, :rectifier_tap_limits), d["rectifier_tap_limits"])
    @test _matches_nt(PFP.get_value(line, :inverter_tap_limits), d["inverter_tap_limits"])
    @test PFP.get_value(line, :base_power) == 100.0
end

@testset "TwoTerminalLCCLine: impedances carry the RAW's ohms" begin
    raw_line = only(PFP.parse_pti(FOURTEEN_BUS_FIXTURE)["TWO-TERMINAL DC"])
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    line = only(PFP.get_components(sys, "TwoTerminalLCCLine"))
    @test PFP.get_value(line, :r) == raw_line["RDC"] == 20.0
    @test PFP.get_value(line, :rectifier_rc) == raw_line["RCR"]
    @test PFP.get_value(line, :rectifier_xc) == raw_line["XCR"] == 0.178
    @test PFP.get_value(line, :inverter_rc) == raw_line["RCI"]
    @test PFP.get_value(line, :inverter_xc) == raw_line["XCI"] == 0.172
    @test PFP.get_value(line, :rectifier_capacitor_reactance) == raw_line["XCAPR"]
    @test PFP.get_value(line, :inverter_capacitor_reactance) == raw_line["XCAPI"]
end

@testset "TwoTerminalVSCLine: g is the reciprocal of the RAW's RDC in siemens" begin
    file = joinpath(@__DIR__, "fixtures", "synthetic_v35_vsc_line.raw")
    raw = replace(
        read_fixture(file),
        "'VSCLINE1    ', 1, 0.0000," => "'VSCLINE1    ', 1, 2.5000,",
    )
    sys = mktempdir() do dir
        path = joinpath(dir, "vsc_line.raw")
        write(path, raw)
        PFP.build_openapi_system(PFP.PowerModelsData(path))
    end
    vsc = only(PFP.get_components(sys, "TwoTerminalVSCLine"))
    @test PFP.get_value(vsc, :g) ≈ 1.0 / 2.5
end

@testset "TwoTerminalVSCLine: RAW IMAX = 0 stores the 9999 kA no-limit value" begin
    file = joinpath(@__DIR__, "fixtures", "synthetic_v35_vsc_line.raw")
    raw = replace(read_fixture(file), " 250.00, 1000.00," => " 250.00, 0.00,")
    sys = mktempdir() do dir
        path = joinpath(dir, "vsc_line.raw")
        write(path, raw)
        PFP.build_openapi_system(PFP.PowerModelsData(path))
    end
    vsc = only(PFP.get_components(sys, "TwoTerminalVSCLine"))
    @test PFP.get_value(vsc, :max_dc_current_from) ≈ 9999.0
    @test PFP.get_value(vsc, :max_dc_current_to) ≈ 9999.0
end

@testset "TwoTerminalVSCLine: an out-of-service AC_VOLTAGE line sets its regulated bus" begin
    # WECC planning cases keep out-of-service VSC lines whose converters have MODE = 1.
    # PowerSystems rejects an AC_VOLTAGE converter whose regulated bus has no setpoint.
    file = joinpath(@__DIR__, "fixtures", "synthetic_v35_vsc_line_out_of_service.raw")
    original = read_fixture(file)
    mode_edits = (
        "     1, 0, 0, 150.000,1.05000," => "     1, 0, 1, 150.000,1.05000,",
        "     3, 0, 0, -20.000,1.02500," => "     3, 0, 1, -20.000,1.02500,",
    )
    for (target, _) in mode_edits
        @test occursin(target, original)
    end
    raw = replace(original, mode_edits...)
    sys = mktempdir() do dir
        path = joinpath(dir, "vsc_line.raw")
        write(path, raw)
        PFP.build_openapi_system(PFP.PowerModelsData(path))
    end
    vsc = only(PFP.get_components(sys, "TwoTerminalVSCLine"))
    @test PFP.get_value(vsc, :available) == false
    @test PFP.get_value(vsc, :ac_control_from) == "AC_VOLTAGE"
    @test PFP.get_value(vsc, :ac_control_to) == "AC_VOLTAGE"
    setpoint(number) = PFP.get_value(
        only(
            b for b in PFP.get_components(sys, "ACBus") if
            PFP.get_value(b, :number) == number
        ),
        :voltage_setpoint,
    )
    # Bus 3 has no in-service regulator, so it takes the line's ACSET.
    @test setpoint(3) == 1.025
    # Bus 1 keeps its in-service generator's VS over the line's 1.05.
    @test setpoint(1) == 1.0
end

@testset "TwoTerminalGenericHVDCLine (matpower): native pminf/pmaxf/... ×baseMVA" begin
    pm = PFP.PowerModelsData(joinpath(MATPOWER_DIR, "case5_dc.m"))
    sys = PFP.build_openapi_system(pm)
    d = only(values(pm.data["dcline"]))
    line = only(PFP.get_components(sys, "TwoTerminalGenericHVDCLine"))
    base = pm.data["baseMVA"]

    @test PFP.get_value(line, :available) == (d["br_status"] == 1)
    @test PFP.get_value(line, :active_power_setpoint) ≈ d["pf"] * base
    @test PFP.get_value(line, :rating) ≈
          maximum(abs, (d["pminf"], d["pmaxf"], d["pmint"], d["pmaxt"])) * base
    limit = PFP.get_value(line, :operational_flow_limit)
    @test limit.from_to_min ≈ max(d["pminf"], 0.0) * base
    @test limit.from_to_max ≈ max(d["pmaxf"], 0.0) * base
    @test limit.to_from_min ≈ max(-d["pmaxf"], 0.0) * base
    @test limit.to_from_max ≈ max(-d["pminf"], 0.0) * base
    @test _matches_nt(
        PFP.get_value(line, :reactive_power_limits_from),
        (min = d["qminf"] * base, max = d["qmaxf"] * base),
    )
    @test _matches_nt(
        PFP.get_value(line, :reactive_power_limits_to),
        (min = d["qmint"] * base, max = d["qmaxt"] * base),
    )
    @test PFP.get_value(line, :base_power) == base
end

@testset "FixedAdmittance: COMPONENT_MVAR Y is natural, undoing the pm dict's system per-unit" begin
    pm = fourteen_bus_pm_data()
    sys = PFP.build_openapi_system(pm)
    base = pm.data["baseMVA"]
    d = only(v for v in values(pm.data["shunt"]) if v["shunt_bus"] == 111)
    shunt = only(
        s for s in PFP.get_components(sys, "FixedAdmittance") if
        PFP.get_value(s, :bus) == PFP.get_bus_id(PFP.get_registry(sys), 111)
    )
    @test PFP.get_value(shunt, :available) == d["status"]
    @test PFP.get_value(shunt, :admittance_units) == "COMPONENT_MVAR"
    @test _matches_nt(
        PFP.get_value(shunt, :y),
        (real = d["gs"] * base, imag = d["bs"] * base),
    )
    # The fixture's bus-111 FIXED SHUNT record declares GL/BL as 100.000/200.000, so
    # COMPONENT_MVAR must read back as the RAW's own MW/MVAr, not the pm dict's 1.0/2.0 pu.
    @test _matches_nt(PFP.get_value(shunt, :y), (real = 100.0, imag = 200.0))
end

@testset "SwitchedAdmittance: control mode mapping, natural Y/Y_increase, VSWLO/VSWHI as the mode's band" begin
    pm = fourteen_bus_pm_data()
    sys = PFP.build_openapi_system(pm)
    base = pm.data["baseMVA"]
    d = only(v for v in values(pm.data["switched_shunt"]) if v["shunt_bus"] == 101)
    @test d["control_mode"] == 1

    shunt = only(
        s for s in PFP.get_components(sys, "SwitchedAdmittance") if
        PFP.get_value(s, :bus) == PFP.get_bus_id(PFP.get_registry(sys), 101)
    )
    @test PFP.get_value(shunt, :control_mode) == "DISCRETE_VOLTAGE"
    @test PFP.get_value(shunt, :number_of_steps) == d["step_number"]
    y_increase = PFP.get_value(shunt, :y_increase)
    @test length(y_increase) == length(d["y_increment"])
    @test all(
        y_increase[i].real == real(d["y_increment"][i]) * base &&
        y_increase[i].imag == imag(d["y_increment"][i]) * base for
        i in eachindex(d["y_increment"])
    )
    # The fixture's bus-101 SWITCHED SHUNT record declares BINIT = 50.00 and B1 = 100.00,
    # so both must read back in the RAW's own MVAr rather than the pm dict's 0.5/1.0 pu.
    # BINIT is the as-set admittance: a PSS/E switched shunt has no fixed base term
    # (#1774), so SwitchedAdmittance dropped the fixed `Y` field entirely — total
    # admittance is `number_engaged` steps of `y_increase`, with `admittance_setting`
    # overriding when present.
    @test PFP.get_value(shunt, :admittance_setting) == 50.0
    @test only(y_increase).imag == 100.0
    # MODSW=1 is a voltage mode: VSWLO/VSWHI land on voltage_limits, the reactive band
    # stays absent.
    @test _matches_nt(
        PFP.get_value(shunt, :voltage_limits),
        (min = d["admittance_limits"][1], max = d["admittance_limits"][2]),
    )
    @test PFP.get_value(shunt, :reactive_power_range_limits) === PFP.ABSENT
    @test PFP.get_value(shunt, :number_engaged) == d["number_engaged"]
end

@testset "_switched_admittance_control_mode rejects an unrecognized MODSW code" begin
    @test_throws IS.DataFormatError PFP._switched_admittance_control_mode(42)
    @test PFP._switched_admittance_control_mode(6) == "DISCRETE_REACTIVE_FACTS"
end

"""A single registered `ACBus`, for the maker-level testset below (kept local so this file
does not depend on the include order of its siblings)."""
function _dc_shunt_bus!(sys::PFP.OpenAPISystem, number::Int, name::AbstractString)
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

@testset "SwitchedAdmittance: a reactive control mode writes reactive_power_range_limits, FIXED writes no band" begin
    for (mode, band) in (
        (3, :reactive_power_range_limits), (4, :reactive_power_range_limits),
        (5, :reactive_power_range_limits), (6, :reactive_power_range_limits),
        (2, :voltage_limits), (0, nothing),
    )
        sys = PFP.OpenAPISystem(100.0)
        reg = PFP.get_registry(sys)
        bus_id = _dc_shunt_bus!(sys, 1, "b1")
        d = Dict{String, Any}(
            "status" => true, "control_mode" => mode, "step_number" => [2],
            "y_increment" => [complex(0.0, 0.5)], "admittance_limits" => (0.2, 0.8),
            "bs" => 0.0, "regulated_bus_number" => 0,
        )
        PFP.make_switched_admittance!(sys, reg, "sh$mode", d, bus_id)
        shunt = only(PFP.get_components(sys, "SwitchedAdmittance"))
        for candidate in (:voltage_limits, :reactive_power_range_limits)
            if candidate == band
                @test _matches_nt(PFP.get_value(shunt, candidate), (min = 0.2, max = 0.8))
            else
                @test PFP.get_value(shunt, candidate) === PFP.ABSENT
            end
        end
    end
end

@testset "TwoTerminalLCCLine: MDC=0 builds as BLOCKED with both setpoints absent" begin
    raw = read(joinpath(@__DIR__, "fixtures", "synthetic_v35_two_terminal_dc.raw"), String)
    blocked = replace(raw, "\"DCTEST1     \",1," => "\"DCTEST1     \",0,")
    path = joinpath(mktempdir(), "blocked.raw")
    write(path, blocked)
    sys = PFP.build_openapi_system(PFP.PowerModelsData(path))
    line = only(PFP.get_components(sys, "TwoTerminalLCCLine"))
    @test PFP.get_value(line, :control_mode) == "BLOCKED"
    @test !PFP.get_value(line, :available)
    @test PFP.get_value(line, :power_transfer_setpoint) === PFP.ABSENT
    @test PFP.get_value(line, :current_transfer_setpoint) === PFP.ABSENT
end

@testset "FACTSControlDevice: PSS/E MODE 0/1/2 maps to OOS/NML/BYP" begin
    pm = fourteen_bus_pm_data()
    sys = PFP.build_openapi_system(pm)
    d = only(values(pm.data["facts"]))
    @test d["control_mode"] == 1

    facts = only(PFP.get_components(sys, "FACTSControlDevice"))
    @test PFP.get_value(facts, :control_mode) == "NML"
    @test PFP.get_value(facts, :available) == d["available"]
    @test PFP.get_value(facts, :max_shunt_current) == d["max_shunt_current"]
    # FCREG = 0 regulates the sending end bus: null `remote_regulated_bus`, and the FACTS
    # VSET lands on that bus.
    @test d["regulated_bus_number"] == 0
    @test PFP.get_value(facts, :remote_regulated_bus) === nothing
    bus = only(
        b for
        b in PFP.get_components(sys, "ACBus") if PFP.get_value(b, :number) == d["bus"]
    )
    @test PFP.get_value(bus, :voltage_setpoint) == d["voltage_setpoint"]
end

@testset "_facts_control_mode: series MODEs 3/4 keep a normal shunt link; IPFC MODEs fail" begin
    @test PFP._facts_control_mode(3) == "NML"
    @test PFP._facts_control_mode(4) == "NML"
    @test_throws IS.DataFormatError PFP._facts_control_mode(5)
end

@testset "FACTS series link: MODE 2 is bypassed, MODE 3 fixed at SET1/SET2, MODE 1 dropped" begin
    raw = read(joinpath(@__DIR__, "modified_14bus_system.raw"), String)
    record = "'FACTS      1',   108,     0,1,"
    series = "     0.000, 0.05000,  100.0,   1,   0.00000,   0.00000,"
    @test occursin(record, raw) && occursin(series, raw)
    for (mode, bypassed) in ((2, true), (3, false), (1, nothing))
        # IMX = 500 MVA, SET1 = 0.001 pu, SET2 = -0.02 pu.
        edited = replace(raw, record => "'FACTS      1',   108,   107,$mode,",
            series => "   500.000, 0.05000,  100.0,   1,   0.00100,  -0.02000,")
        path = joinpath(mktempdir(), "facts_mode_$mode.raw")
        write(path, edited)
        if isnothing(bypassed)
            sys =
                Test.@test_logs (:warn, r"MODE 1 is not supported") match_mode = :any PFP.build_openapi_system(
                    PFP.PowerModelsData(path))
            @test isempty(PFP.get_components(sys, "SeriesCompensator"))
            continue
        end
        sys = PFP.build_openapi_system(PFP.PowerModelsData(path))
        compensator = only(PFP.get_components(sys, "SeriesCompensator"))
        @test PFP.get_value(compensator, :bypassed) == bypassed
        @test PFP.get_value(compensator, :rating) == 500.0
        @test PFP.get_value(compensator, :r) == (mode == 3 ? 0.001 : 0.0)
        @test PFP.get_value(compensator, :x) == (mode == 3 ? -0.02 : 0.0)
        @test PFP.get_value(
            only(PFP.get_components(sys, "FACTSControlDevice")),
            :control_mode,
        ) ==
              (mode == 2 ? "BYP" : "NML")
    end
end

"""Minimal two-bus, two-area pm dict for the AreaInterchange undefined-area skip path."""
function _two_area_pm_data(; power_transfer::Float64 = 50.0, area_to::Int = 2)
    bus = Dict{String, Any}(
        "1" => Dict{String, Any}(
            "bus_i" => 1, "bus_type" => 3, "area" => 1, "zone" => 1,
            "base_kv" => 138.0,
            "va" => 0.0, "vm" => 1.0, "vmin" => 0.9, "vmax" => 1.1, "name" => "b1",
        ),
        "2" => Dict{String, Any}(
            "bus_i" => 2, "bus_type" => 1, "area" => 2, "zone" => 1,
            "base_kv" => 138.0,
            "va" => 0.0, "vm" => 1.0, "vmin" => 0.9, "vmax" => 1.1, "name" => "b2",
        ),
    )
    return Dict{String, Any}(
        "baseMVA" => 100.0,
        "source_type" => "pti",
        "bus" => bus,
        "load" => Dict{String, Any}(),
        "interarea_transfer" => Dict{String, Any}(
            "1" => Dict{String, Any}(
                "area_from" => 1, "area_to" => area_to, "transfer_id" => "1",
                "power_transfer" => power_transfer, "index" => 1,
            ),
        ),
    )
end

@testset "AreaInterchange.scheduled_transfer is PTRAN in natural MW" begin
    pm = PFP.PowerModelsData(
        joinpath(@__DIR__, "fixtures", "synthetic_v35_interarea_transfer.raw"),
    )
    d = only(values(pm.data["interarea_transfer"]))
    # PTRAN is "MW comprising this transfer" (PSS/E manual) and `_make_per_unit!` never
    # touches `interarea_transfer`, so it reaches the reader as natural MW.
    @test d["power_transfer"] == 25.0
    @test pm.data["baseMVA"] == 100.0

    sys = PFP.build_openapi_system(pm)
    ai = only(PFP.get_components(sys, "AreaInterchange"))
    @test PFP.get_value(ai, :name) == "1_2_A"
    @test PFP.get_value(ai, :scheduled_transfer) == 25.0  # not 25 * 100 (#74)
    @test _matches_nt(
        PFP.get_value(ai, :flow_limits),
        (from_to = -1.0e6, to_from = 1.0e6),
    )
    @test PFP.get_value(ai, :base_power) == 100.0
    @test PFP.get_value(ai, :available)
end

@testset "read_area_interchanges! warns and skips a transfer referencing an undefined area" begin
    data = _two_area_pm_data(; area_to = 3)
    sys = PFP.OpenAPISystem(Float64(data["baseMVA"]))
    PFP.read_loadzones!(sys, data)
    PFP.read_bus!(sys, PFP.RecordedOutputs(data["source_type"]), data)
    Test.@test_logs (:warn, r"undefined area") PFP.read_area_interchanges!(sys, data)
    @test isempty(PFP.get_components(sys, "AreaInterchange"))
end

@testset "read_area_interchanges! is a no-op for matpower source data" begin
    data = _two_area_pm_data()
    data["source_type"] = "matpower"
    sys = PFP.OpenAPISystem(Float64(data["baseMVA"]))
    PFP.read_loadzones!(sys, data)
    PFP.read_bus!(sys, PFP.RecordedOutputs(data["source_type"]), data)
    PFP.read_area_interchanges!(sys, data)
    @test isempty(PFP.get_components(sys, "AreaInterchange"))
end

"""Minimal synthetic `vscline` entry for the DC_POWER/AC_POWER_FACTOR case. No fixture
on hand carries a `vscline` section."""
function _synthetic_vscline_dict()
    return Dict{String, Any}(
        "available" => true,
        "f_bus" => 1, "t_bus" => 2,
        "pf" => 0.05, "qf" => 0.01, "qt" => -0.01,
        "rating" => 1.0,
        "pminf" => -1.0, "pmaxf" => 1.0, "pmint" => -1.0, "pmaxt" => 1.0,
        "qminf" => -0.5, "qmaxf" => 0.5, "qmint" => -0.5, "qmaxt" => 0.5,
        "r" => 0.5, "if" => 10.0,
        "dc_voltage_control_from" => false, "ac_voltage_control_from" => false,
        "dc_voltage_control_to" => false, "ac_voltage_control_to" => false,
        "dc_setpoint_from" => 0.02, "ac_setpoint_from" => 1.0,
        "dc_setpoint_to" => -0.02, "ac_setpoint_to" => 1.0,
        "converter_loss_from" => IS.LinearCurve(0.001, 0.002),
        "converter_loss_to" => IS.LinearCurve(0.001, 0.002),
        "max_dc_current_from" => 100.0, "max_dc_current_to" => 100.0,
        "rating_from" => 1.0, "rating_to" => 1.0,
        "power_factor_weighting_fraction_from" => 1.0,
        "power_factor_weighting_fraction_to" => 1.0,
        "rated_dc_voltage" => 100.0,
        "base_voltage_from" => 138.0, "base_voltage_to" => 138.0,
    )
end

@testset "TwoTerminalVSCLine: DC_POWER/AC_POWER_FACTOR case ×sys_mbase where PFFP pre-scales" begin
    data = merge(
        Dict{String, Any}(
            "baseMVA" => 100.0, "source_type" => "pti",
            "bus" => Dict{String, Any}(
                "1" => Dict{String, Any}(
                    "bus_i" => 1, "bus_type" => 3, "area" => 1, "zone" => 1,
                    "base_kv" => 138.0, "va" => 0.0, "vm" => 1.0, "vmin" => 0.9,
                    "vmax" => 1.1, "name" => "b1",
                ),
                "2" => Dict{String, Any}(
                    "bus_i" => 2, "bus_type" => 1, "area" => 1, "zone" => 1,
                    "base_kv" => 138.0, "va" => 0.0, "vm" => 1.0, "vmin" => 0.9,
                    "vmax" => 1.1, "name" => "b2",
                ),
            ),
            "load" => Dict{String, Any}(),
        ),
    )
    sys = PFP.OpenAPISystem(Float64(data["baseMVA"]))
    PFP.read_loadzones!(sys, data)
    PFP.read_bus!(sys, PFP.RecordedOutputs(data["source_type"]), data)
    reg = PFP.get_registry(sys)
    from_id = PFP.get_bus_id(reg, 1)
    to_id = PFP.get_bus_id(reg, 2)

    d = _synthetic_vscline_dict()
    PFP.make_vscline!(sys, reg, "vsc1", d, from_id, to_id, PFP.get_base_power(sys))
    vsc = only(PFP.get_components(sys, "TwoTerminalVSCLine"))
    @test PFP.get_value(vsc, :dc_control_from) == "DC_POWER"
    @test PFP.get_value(vsc, :ac_control_from) == "AC_POWER_FACTOR"
    @test PFP.get_value(vsc, :rating) ≈ 1.0 * 100.0
    @test PFP.get_value(vsc, :dc_power_setpoint_from) ≈ 0.02 * 100.0
    @test PFP.get_value(vsc, :dc_voltage_setpoint_from) === PFP.ABSENT
    @test PFP.get_value(vsc, :power_factor_setpoint_from) == 1.0
    @test PFP.get_value(vsc, :remote_regulated_bus_from) === nothing
    # The pm dict keeps the RAW's RDC in ohms: r = 0.5 ohm, so g = 2 S.
    @test PFP.get_value(vsc, :g) ≈ 1.0 / 0.5
    @test PFP.get_value(vsc, :max_dc_current_from) ≈ 100.0 / 1000
    @test PFP.get_value(vsc, :rated_dc_voltage) == 100.0
    @test PFP.get_value(vsc, :rated_ac_voltage_from) == 138.0
    @test PFP.get_value(vsc, :rated_ac_voltage_to) == 138.0
end

@testset "TwoTerminalVSCLine: build_openapi_system threads each converter's AC base kV onto rated_ac_voltage_from/to" begin
    # The AC-side base kV (base_voltage_from/base_voltage_to, see test_parse_psse.jl) is
    # captured into the pm dict and threaded onto the document as
    # rated_ac_voltage_from/to (see make_vscline!'s docstring).
    file = joinpath(@__DIR__, "fixtures", "synthetic_v35_vsc_line.raw")
    sys = PFP.build_openapi_system(PFP.PowerModelsData(file))
    vsc = only(PFP.get_components(sys, "TwoTerminalVSCLine"))
    @test PFP.get_value(vsc, :rated_dc_voltage) == 150.0
    @test PFP.get_value(vsc, :rated_ac_voltage_from) == 200.0
    @test PFP.get_value(vsc, :rated_ac_voltage_to) == 138.0
end

@testset "TwoTerminalVSCLine: make_vscline! writes DC_VOLTAGE/AC_VOLTAGE setpoints in kV" begin
    # The schema keeps HVDC voltages in kV only. PSS/E reports a voltage-controlling DC
    # setpoint as p.u. of rated_dc_voltage and an AC setpoint as p.u. of the converter's AC
    # bus base, so make_vscline! multiplies each by its base: 1.03 * 100 kV and 1.02 * 138 kV.
    data = Dict{String, Any}(
        "baseMVA" => 100.0, "source_type" => "pti",
        "bus" => Dict{String, Any}(
            "1" => Dict{String, Any}(
                "bus_i" => 1, "bus_type" => 3, "area" => 1, "zone" => 1,
                "base_kv" => 138.0, "va" => 0.0, "vm" => 1.0, "vmin" => 0.9,
                "vmax" => 1.1, "name" => "b1",
            ),
            "2" => Dict{String, Any}(
                "bus_i" => 2, "bus_type" => 1, "area" => 1, "zone" => 1,
                "base_kv" => 138.0, "va" => 0.0, "vm" => 1.0, "vmin" => 0.9,
                "vmax" => 1.1, "name" => "b2",
            ),
        ),
        "load" => Dict{String, Any}(),
    )
    sys = PFP.OpenAPISystem(Float64(data["baseMVA"]))
    PFP.read_loadzones!(sys, data)
    PFP.read_bus!(sys, PFP.RecordedOutputs(data["source_type"]), data)
    reg = PFP.get_registry(sys)
    from_id = PFP.get_bus_id(reg, 1)
    to_id = PFP.get_bus_id(reg, 2)

    d_dc = _synthetic_vscline_dict()
    d_dc["dc_voltage_control_from"] = true
    d_dc["dc_setpoint_from"] = 1.03
    PFP.make_vscline!(sys, reg, "vsc2", d_dc, from_id, to_id, 100.0)
    vsc_dc = only(
        filter(
            c -> PFP.get_value(c, :name) == "vsc2",
            PFP.get_components(sys, "TwoTerminalVSCLine"),
        ),
    )
    @test PFP.get_value(vsc_dc, :dc_control_from) == "DC_VOLTAGE"
    @test PFP.get_value(vsc_dc, :dc_voltage_setpoint_from) ≈ 103.0
    @test PFP.get_value(vsc_dc, :dc_power_setpoint_from) === PFP.ABSENT
    # make_vscline! has no pm dict source for voltage_limits_from — PSS/E's VSC record carries
    # no DC-bus voltage bound — so it stays unset rather than defaulting to a placeholder
    # range (see "unset properties are absent, not null" in test_openapi_serialize.jl).
    @test PFP.get_value(vsc_dc, :voltage_limits_from) === PFP.ABSENT

    d_ac = _synthetic_vscline_dict()
    d_ac["ac_voltage_control_from"] = true
    d_ac["ac_setpoint_from"] = 1.02
    PFP.make_vscline!(sys, reg, "vsc3", d_ac, from_id, to_id, 100.0)
    vsc_ac = only(
        filter(
            c -> PFP.get_value(c, :name) == "vsc3",
            PFP.get_components(sys, "TwoTerminalVSCLine"),
        ),
    )
    @test PFP.get_value(vsc_ac, :ac_control_from) == "AC_VOLTAGE"
    # The AC voltage setpoint is the regulated bus's `voltage_setpoint`, not a converter field.
    @test PFP.get_value(vsc_ac, :remote_regulated_bus_from) === nothing
    @test PFP.get_value(vsc_ac, :power_factor_setpoint_from) === PFP.ABSENT
    # See the vsc_dc case above: voltage_limits_to has no pm dict source.
    @test PFP.get_value(vsc_ac, :voltage_limits_to) === PFP.ABSENT
end

@testset "TwoTerminalVSCLine: voltage setpoints take kV, power setpoints MW" begin
    # No unit basis selects the voltage setpoints any more: each is a kV magnitude, whatever
    # the control mode, and the power and power-factor setpoints keep their own units.
    vsc = PFP.stage(PFP.PO.TwoTerminalVSCLine)
    PFP.set_value!(vsc, :power_units, "NATURAL_UNITS")
    PFP.set_value!(vsc, :dc_control_from, "DC_VOLTAGE")
    PFP.set_value!(vsc, :dc_voltage_setpoint_from, 515.0, "kV")
    @test PFP.get_value(vsc, :dc_voltage_setpoint_from) == 515.0

    # DC_VOLTAGE_DROOP selects the same field.
    PFP.set_value!(vsc, :dc_control_from, "DC_VOLTAGE_DROOP")
    PFP.set_value!(vsc, :dc_voltage_setpoint_from, 515.0, "kV")
    @test PFP.get_value(vsc, :dc_voltage_setpoint_from) == 515.0

    PFP.set_value!(vsc, :dc_control_to, "DC_VOLTAGE")
    PFP.set_value!(vsc, :dc_voltage_setpoint_to, 515.0, "kV")
    @test PFP.get_value(vsc, :dc_voltage_setpoint_to) == 515.0

    PFP.set_value!(vsc, :dc_power_setpoint_to, 40.0, "MW")
    @test PFP.get_value(vsc, :dc_power_setpoint_to) == 40.0
    PFP.set_value!(vsc, :power_factor_setpoint_to, 0.95, "1")
    @test PFP.get_value(vsc, :power_factor_setpoint_to) == 0.95
end

@testset "SwitchedAdmittance: an unsolved v35 shunt with BINIT as a starting value has no admittance_setting" begin
    pm = PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "v35_switched_shunt.raw"))
    sys = PFP.build_openapi_system(pm)
    shunt = only(
        s for s in PFP.get_components(sys, "SwitchedAdmittance") if
        PFP.get_value(s, :bus) == PFP.get_bus_id(PFP.get_registry(sys), 2) &&
        PFP.get_value(s, :control_mode) == "DISCRETE_VOLTAGE"
    )
    @test isnothing(PFP.get_value(shunt, :admittance_setting))
    @test PFP.get_value(shunt, :number_engaged) == [3, 0]
end

_loss_data(curve) = curve.value_curve.value.function_data.value

@testset "TwoTerminalVSCLine: the constant converter loss is ALOSS in MW, BLOSS a ratio" begin
    file = joinpath(@__DIR__, "fixtures", "synthetic_v35_vsc_line.raw")
    # baseMVA other than 100, ALOSS = 1000 kW and, on the second run, MINLOSS = 2000 kW.
    base = replace(read_fixture(file), r"(?m)^0,  100\.00," => "0,  250.00,")
    floored = replace(base, "1.5000,  0.00," => "1.5000,  2000.00,")
    for (raw, logs) in ((base, ()), (floored, ((:warn, r"VSCLINE1.*MINLOSS floor"),)))
        pm = mktempdir() do dir
            path = joinpath(dir, "vsc_line.raw")
            write(path, raw)
            return @test_logs(logs..., match_mode = :any, PFP.PowerModelsData(path))
        end
        @test pm.data["baseMVA"] == 250.0
        vsc = only(
            PFP.get_components(PFP.build_openapi_system(pm), "TwoTerminalVSCLine"),
        )
        for side in (:converter_loss_from, :converter_loss_to)
            loss = _loss_data(PFP.get_value(vsc, side))
            @test loss.constant_term ≈ 1.0
            # kW per DC ampere on 150 kV is MW of loss per MW of DC power.
            @test loss.proportional_term ≈ 1.5 / 150.0
        end
    end
end

@testset "TwoTerminalGenericHVDCLine: the constant loss of a MATPOWER dcline is in MW" begin
    text = """
    function mpc = dc_loss
    mpc.version = '2';
    mpc.baseMVA = 250;
    mpc.bus = [
    1 3 0 0 0 0 1 1.0 0 230 1 1.1 0.9;
    2 2 0 0 0 0 1 1.0 0 230 1 1.1 0.9;
    ];
    mpc.gen = [
    1 10 0 50 -50 1.0 250 1 100 0;
    2 10 0 50 -50 1.0 250 1 100 0;
    ];
    mpc.branch = [
    1 2 0.01 0.1 0 100 100 100 0 0 1 -30 30;
    ];
    mpc.dcline = [
    1 2 1 10 9 0 0 1 1 1 20 -10 10 -10 10 2.0 0.05;
    ];
    """
    pm = mktempdir() do dir
        path = joinpath(dir, "dc_loss.m")
        write(path, text)
        return PFP.PowerModelsData(path)
    end
    line = only(
        PFP.get_components(PFP.build_openapi_system(pm), "TwoTerminalGenericHVDCLine"),
    )
    loss = _loss_data(PFP.get_value(line, :loss))
    @test loss.constant_term ≈ 2.0
    @test loss.proportional_term ≈ 0.05
end
