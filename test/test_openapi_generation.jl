# Every real generator fixture on hand has `mbase == sys_mbase`, so per-unit base
# handling is verified against synthetic generators with `mbase != sys_mbase`.

function _bus_component(sys, number::Int)
    return only(
        b for b in PFP.get_components(sys, "ACBus") if PFP.get_value(b, :number) == number
    )
end

"""A single registered `ACBus`, for tests that exercise a `make_*!`/`_make_generator!`
maker directly rather than through `build_openapi_system`."""
function _register_test_bus!(sys::PFP.OpenAPISystem)
    reg = PFP.get_registry(sys)
    bus = PFP.stage(PFP.PC.ACBus)
    id = PFP.register_bus!(reg, 1, "b1")
    PFP.set_value!(bus, :id, id)
    PFP.set_value!(bus, :number, 1)
    PFP.set_value!(bus, :name, "b1")
    PFP.set_value!(bus, :available, true)
    PFP.set_value!(bus, :bustype, "PQ")
    PFP.set_value!(bus, :base_voltage, 100.0, "kV")
    PFP.set_value!(bus, :voltage_limits, (min = 0.9, max = 1.1), "pu")
    PFP.add_component!(sys, bus)
    return id
end

@testset "read_generation! on the 14-bus fixture makes only ThermalStandard" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    @test length(PFP.get_components(sys, "ThermalStandard")) == 7
    for t in (
        "HydroDispatch", "RenewableDispatch", "RenewableNonDispatch",
        "SynchronousCondenser", "EnergyReservoirStorage",
    )
        @test isempty(PFP.get_components(sys, t))
    end
end

@testset "ThermalStandard fields convert system pu to natural units, mbase == sys_mbase" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    data = fourteen_bus_pm_data().data
    sys_mbase = PFP.get_base_power(sys)
    regulating_buses = (101, 108, 110)
    for gen in PFP.get_components(sys, "ThermalStandard")
        d = only(
            v for v in values(data["gen"]) if
            PFP._get_pm_dict_name(v) == PFP.get_value(gen, :name)
        )
        mbase = d["mbase"]
        base_conversion = sys_mbase / mbase
        if data["bus"][d["gen_bus"]]["bus_type"] == 3
            @test isnothing(PFP.get_value(gen, :active_power_setpoint))
        else
            @test PFP.get_value(gen, :active_power_setpoint) ≈
                  d["pg"] * base_conversion * mbase
        end
        if d["gen_bus"] in regulating_buses
            @test isnothing(PFP.get_value(gen, :reactive_power_setpoint))
        else
            @test PFP.get_value(gen, :reactive_power_setpoint) ≈
                  d["qg"] * base_conversion * mbase
        end
        @test PFP.get_value(gen, :rating) ≈
              sqrt(d["pmax"]^2 + d["qmax"]^2) * base_conversion * mbase
        @test PFP.get_value(gen, :active_power_limits).min ≈
              d["pmin"] * base_conversion * mbase
        @test PFP.get_value(gen, :active_power_limits).max ≈
              d["pmax"] * base_conversion * mbase
        @test PFP.get_value(gen, :base_power) == mbase
        if iszero(d["gen_status"])
            @test PFP.get_value(gen, :status) == "OFFLINE"
        else
            @test PFP.get_value(gen, :status) == "ONLINE"
        end
        @test PFP.get_value(gen, :prime_mover_type) == "OT"
        @test PFP.get_value(gen, :fuel) == "OTHER"
        bus = _bus_component(sys, d["gen_bus"])
        @test PFP.get_value(gen, :bus) == PFP.get_value(bus, :id)
    end
end

@testset "14-bus reactive setpoints: offline and WMOD 2 generators keep QG, regulating ones drop it" begin
    pm = fourteen_bus_pm_data()
    gens = values(pm.data["gen"])
    offline = only(g for g in gens if g["gen_bus"] == 110)
    wmod2 = only(g for g in gens if g["gen_bus"] == 108)
    offline["gen_status"] = 0
    wmod2["m_control_mode"] = 2
    sys = PFP.build_openapi_system(pm)
    setpoint(bus) = PFP.get_value(
        only(
            g for g in PFP.get_components(sys, "ThermalStandard") if
            PFP.get_value(g, :bus) == PFP.get_value(_bus_component(sys, bus), :id)
        ),
        :reactive_power_setpoint,
    )
    @test setpoint(110) ≈ 2708.623
    @test setpoint(108) ≈ -4.997
    @test setpoint(111) ≈ 784.759
end

@testset "a voltage-regulating generator carries no reactive power setpoint" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    bus = _register_test_bus!(sys)
    d = Dict{String, Any}(
        "mbase" => 100.0, "gen_status" => true, "pg" => 0.6, "qg" => 0.1,
        "pmax" => 0.8, "pmin" => 0.0, "qmax" => 0.3, "qmin" => -0.3,
        "voltage_regulating" => true,
    )
    PFP.make_thermal_generator!(sys, reg, bus, d, "g1", 100.0)
    PFP.make_synchronous_condenser!(sys, reg, bus, d, "sc1", 100.0)
    d["voltage_regulating"] = false
    PFP.make_synchronous_condenser!(sys, reg, bus, d, "sc2", 100.0)
    gen = only(PFP.get_components(sys, "ThermalStandard"))
    @test PFP.get_value(gen, :active_power_setpoint) ≈ 60.0
    @test isnothing(PFP.get_value(gen, :reactive_power_setpoint))
    conds = Dict(
        PFP.get_value(c, :name) => c for
        c in PFP.get_components(sys, "SynchronousCondenser")
    )
    @test PFP.get_value(conds["sc1"], :control_mode) == "VOLTAGE"
    @test isnothing(PFP.get_value(conds["sc1"], :reactive_power_setpoint))
    @test PFP.get_value(conds["sc2"], :control_mode) == "FIXED"
    @test PFP.get_value(conds["sc2"], :reactive_power_setpoint) ≈ 10.0
end

"""The 14-bus system with `fields` (system per unit) written over the pm dict entry of its
generator at PV bus 110."""
function _fourteen_bus_system_with_pv_machine(fields::Pair...)
    pm = fourteen_bus_pm_data()
    gen = only(g for g in values(pm.data["gen"]) if g["gen_bus"] == 110)
    merge!(gen, Dict{String, Any}(fields...))
    return PFP.build_openapi_system(pm)
end

function _machine_at(sys, type_name::AbstractString, number::Int)
    bus_id = PFP.get_value(_bus_component(sys, number), :id)
    return only(
        g for g in PFP.get_components(sys, type_name) if PFP.get_value(g, :bus) == bus_id
    )
end

@testset "a machine at a PV bus with equal or reversed Q limits regulates, limits as written" begin
    for (qmin, qmax) in ((0.5, 0.5), (0.5, -0.5))
        sys = _fourteen_bus_system_with_pv_machine("qmin" => qmin, "qmax" => qmax)
        gen = _machine_at(sys, "ThermalStandard", 110)
        @test isnothing(PFP.get_value(gen, :reactive_power_setpoint))
        @test _matches_nt(
            PFP.get_value(gen, :reactive_power_limits),
            (min = 100 * qmin, max = 100 * qmax),
        )
    end
end

@testset "a synchronous condenser's control mode follows regulation, not its Q limits" begin
    # QG of the machine at PV bus 110 is 2708.623 MVAr.
    for (label, fields, control_mode, setpoint) in (
        ("qmax > qmin", ("qmin" => -0.5, "qmax" => 0.5), "VOLTAGE", nothing),
        ("qmin == qmax", ("qmin" => 0.5, "qmax" => 0.5), "VOLTAGE", nothing),
        ("qmin == qmax, WMOD 3",
            ("qmin" => 0.5, "qmax" => 0.5, "m_control_mode" => 3), "FIXED", 2708.623),
        ("qmin == qmax, out of service",
            ("qmin" => 0.5, "qmax" => 0.5, "gen_status" => 0), "FIXED", 2708.623),
    )
        @testset "$label" begin
            sys = _fourteen_bus_system_with_pv_machine(
                "fuel" => "SYNC_COND", "type" => "SYNC_COND", fields...,
            )
            condenser = _machine_at(sys, "SynchronousCondenser", 110)
            @test PFP.get_value(condenser, :control_mode) == control_mode
            if isnothing(setpoint)
                @test isnothing(PFP.get_value(condenser, :reactive_power_setpoint))
            else
                @test PFP.get_value(condenser, :reactive_power_setpoint) ≈ setpoint
            end
        end
    end
end

@testset "ThermalStandard fields are per-unit-on-own-mbase under COMPONENT_BASE, mbase != sys_mbase" begin
    # sys_mbase=100, mbase=50: every 14-bus generator states mbase == sys_mbase (see this
    # file's header), so COMPONENT_BASE's own-base division is only distinguishable from the
    # system base on a synthetic generator, same reason the renewable tests below
    # build one directly rather than through build_openapi_system.
    #
    # NATURAL_UNITS would store natural_MW = pg * base_conversion * mbase, where
    # base_conversion = sys_mbase / mbase (see the mbase == sys_mbase testset above).
    # COMPONENT_BASE divides that by the generator's own mbase: pu = natural_MW / mbase =
    # pg * base_conversion = pg * (sys_mbase / mbase) -- i.e. the raw system-per-unit value
    # rescaled onto the device's own base, independent of `mbase`'s absolute value.
    sys = PFP.OpenAPISystem(100.0; power_units = "COMPONENT_BASE")
    reg = PFP.get_registry(sys)
    bus = _register_test_bus!(sys)
    d = Dict{String, Any}(
        "mbase" => 50.0, "gen_status" => true, "pg" => 0.6, "qg" => 0.1,
        "pmax" => 0.8, "pmin" => 0.0, "qmax" => 0.3, "qmin" => -0.3,
    )
    PFP.make_thermal_generator!(sys, reg, bus, d, "g1", 100.0)
    PFP.apply_device_base_conversion!(sys)
    gen = only(PFP.get_components(sys, "ThermalStandard"))
    base_conversion = 100.0 / 50.0
    @test PFP.get_value(gen, :active_power_setpoint) ≈ d["pg"] * base_conversion
    @test PFP.get_value(gen, :reactive_power_setpoint) ≈ d["qg"] * base_conversion
    @test PFP.get_value(gen, :active_power_limits).min ≈ d["pmin"] * base_conversion
    @test PFP.get_value(gen, :active_power_limits).max ≈ d["pmax"] * base_conversion
    @test PFP.get_value(gen, :reactive_power_limits).min ≈ d["qmin"] * base_conversion
    @test PFP.get_value(gen, :reactive_power_limits).max ≈ d["qmax"] * base_conversion
    @test PFP.get_value(gen, :base_power) == 50.0
    # ramp_limits (quantity ActivePowerChangeRate, MW/min) belongs to this pass's
    # power-family quantity set: with no ramp_agc/ramp_10/ramp_30 in `d`, it falls back to
    # abs(pmax) per minute, which COMPONENT_BASE then states on the device base.
    @test PFP.get_value(gen, :ramp_limits).up ≈ d["pmax"] * base_conversion
    @test PFP.get_value(gen, :ramp_limits).down ≈ d["pmax"] * base_conversion
end

@testset "an out-of-service Matpower generator maps to OFFLINE, an in-service one to ONLINE" begin
    base_d = Dict{String, Any}(
        "mbase" => 100.0, "pg" => 0.0, "qg" => 0.0, "pmax" => 10.0, "pmin" => 0.0,
        "qmax" => 5.0, "qmin" => -5.0,
    )
    for (gen_status, expected) in ((0, "OFFLINE"), (1, "ONLINE"))
        sys = PFP.OpenAPISystem(100.0)
        reg = PFP.get_registry(sys)
        bus = _register_test_bus!(sys)
        d = merge(base_d, Dict{String, Any}("gen_status" => gen_status))
        PFP.make_thermal_generator!(sys, reg, bus, d, "g1", 100.0)
        gen = only(PFP.get_components(sys, "ThermalStandard"))
        @test PFP.get_value(gen, :status) == expected
    end
end

@testset "every 14-bus generator's real POLYNOMIAL cost (model=2) matches the hand-derived coefficients" begin
    # Every gen has cost=[100.0, 0.0], ncost=2, mbase == sys_mbase == 100: PowerModels'
    # own per-unit correction scaled the synthetic PSS/E default (proportional_term=1.0,
    # constant_term=0.0) by mva_base, and PSCB's `/ sys_mbase^i` undoes exactly that.
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    for gen in PFP.get_components(sys, "ThermalStandard")
        # `set_value!` routes `operation_cost` through OpenAPI.jl's oneOf `setproperty!`,
        # which wraps the assigned `PC.ThermalGenerationCost` in a
        # `ThermalStandardOperationCost(value = ...)` — unwrap with `.value`, matching
        # PowerTableDataParser's own test convention.
        cost = PFP.get_value(gen, :operation_cost).value
        @test cost.fixed == 0.0
        @test cost.start_up.value == 0.0
        @test cost.shut_down == 0.0
        # variable_operation_cost is a `ProductionVariableCostCurve` oneOf wrapper
        # (`Union{CostCurve, EnergyInputCurve}`) now, one `.value` deep from the CostCurve itself.
        variable = cost.variable_operation_cost.value
        @test variable.power_units.value == "NATURAL_UNITS"
        function_data = variable.value_curve.value.function_data.value
        @test function_data.function_type == "LINEAR"
        @test function_data.proportional_term == 1.0
        @test function_data.constant_term == 0.0
    end
end

@testset "a real POLYNOMIAL cost (model=2) from case5.m matches by-hand division" begin
    pm = PFP.PowerModelsData(joinpath(MATPOWER_DIR, "case5.m"))
    sys = PFP.build_openapi_system(pm)
    data = pm.data
    sys_mbase = data["baseMVA"]
    for gen in PFP.get_components(sys, "ThermalStandard")
        d = only(
            v for v in values(data["gen"]) if
            PFP._get_pm_dict_name(v) == PFP.get_value(gen, :name)
        )
        c1, c0 = d["cost"]
        expected_proportional = c1 / sys_mbase
        cost = PFP.get_value(gen, :operation_cost).value
        fd = cost.variable_operation_cost.value.value_curve.value.function_data.value
        @test fd.proportional_term ≈ expected_proportional
        @test fd.constant_term == 0.0
        @test cost.fixed == 0.0
    end
end

@testset "MATPOWER costs are the gencost values in \$/h against MW" begin
    pm = PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "matpower_cost_units.m"))
    # Costs are natural in either document convention, so both give the same curves.
    for power_units in PFP.UNIT_SYSTEMS
        sys = PFP.build_openapi_system(pm; power_units = power_units)
        costs = Dict(
            PFP.get_value(gen, :name) => PFP.get_value(gen, :operation_cost).value for
            gen in PFP.get_components(sys, "ThermalStandard")
        )
        # gencost: 2 1500 0 3  0.02 16 200
        quadratic = costs["gen-1"]
        curve = quadratic.variable_operation_cost.value
        @test curve.power_units.value == "NATURAL_UNITS"
        fd = curve.value_curve.value.function_data.value
        @test fd.quadratic_term ≈ 0.02
        @test fd.proportional_term ≈ 16.0
        @test fd.constant_term == 0.0
        @test quadratic.fixed ≈ 200.0
        @test quadratic.start_up.value == 1500.0
        # gencost: 1 0 0 3  10 300  40 900  60 1600; the first segment meets x = 0 at 100.
        piecewise = costs["gen-2"]
        curve = piecewise.variable_operation_cost.value
        @test curve.power_units.value == "NATURAL_UNITS"
        fd = curve.value_curve.value.function_data.value
        @test piecewise.fixed ≈ 100.0
        @test [p.x for p in fd.points] ≈ [10.0, 40.0, 60.0]
        @test [p.y for p in fd.points] ≈ [300.0, 900.0, 1600.0] .- 100.0
    end
end

@testset "a real PIECEWISE_LINEAR cost (model=1, case5_pwlc.m) shifts points by the fixed cost" begin
    pm = PFP.PowerModelsData(joinpath(MATPOWER_DIR, "case5_pwlc.m"))
    sys = PFP.build_openapi_system(pm)
    data = pm.data
    sys_mbase = data["baseMVA"]
    for gen in PFP.get_components(sys, "ThermalStandard")
        d = only(
            v for v in values(data["gen"]) if
            PFP._get_pm_dict_name(v) == PFP.get_value(gen, :name)
        )
        cost_component = d["cost"]
        power_p = [c for (ix, c) in enumerate(cost_component) if isodd(ix)]
        cost_p = [c for (ix, c) in enumerate(cost_component) if iseven(ix)]
        points = collect(zip(power_p, cost_p))
        first_x, first_y = first(points)
        slope = (points[2][2] - points[1][2]) / (points[2][1] - points[1][1])
        fixed = max(0.0, first_y - slope * first_x)

        cost = PFP.get_value(gen, :operation_cost).value
        @test cost.fixed ≈ fixed
        fd = cost.variable_operation_cost.value.value_curve.value.function_data.value
        @test fd.function_type == "PIECEWISE_LINEAR"
        @test length(fd.points) == length(points)
        # The pm dict holds x per-unit on the system base; the document carries MW.
        for (p, (x, y)) in zip(fd.points, points)
            @test p.x ≈ x * sys_mbase
            @test p.y ≈ y - fixed
        end
    end
end

@testset "no \"model\" key gives a zero natural-unit cost (PSCB's own fallback)" begin
    d = Dict{String, Any}(
        "mbase" => 100.0, "gen_status" => true, "pg" => 2.0, "qg" => -0.5,
        "pmax" => 99.99, "pmin" => -99.99, "qmax" => 99.99, "qmin" => -99.99,
    )
    cost = @test_logs (:warn, r"cost data not included") PFP.make_thermal_cost(
        "g",
        d,
        100.0,
    )
    @test cost.fixed == 0.0
    @test cost.start_up.value == 0.0
    @test cost.shut_down == 0.0
    # variable_operation_cost is a `ProductionVariableCostCurve` oneOf wrapper
    # (`Union{CostCurve, EnergyInputCurve}`) now, one `.value` deep from the CostCurve itself.
    cost_curve = cost.variable_operation_cost.value
    @test cost_curve.power_units.value == "NATURAL_UNITS"
    fd = cost_curve.value_curve.value.function_data.value
    @test fd.function_type == "LINEAR"
    @test fd.proportional_term == 0.0
    @test fd.constant_term == 0.0
end

@testset "a POLYNOMIAL cost is quadratic only with a nonzero quadratic coefficient" begin
    function cost_data(coefficients)
        d = Dict{String, Any}(
            "model" => 2, "cost" => coefficients, "ncost" => length(coefficients),
            "startup" => 0.0, "shutdown" => 0.0,
        )
        cost = PFP.make_thermal_cost("g", d, 100.0)
        curve = cost.variable_operation_cost.value.value_curve.value
        return curve.function_data.value, cost.fixed
    end

    # The coefficients are per-unit on the system base, highest degree first.
    for (coefficients, proportional, fixed) in (
        ([0.0, 1600.0, 200.0], 16.0, 200.0),  # zero quadratic
        ([1600.0, 200.0], 16.0, 200.0),  # absent quadratic
        ([200.0], 0.0, 200.0),  # constant only
        (Float64[], 0.0, 0.0),
    )
        fd, fixed_cost = cost_data(coefficients)
        @test fd.function_type == "LINEAR"
        @test fd.proportional_term == proportional
        @test fd.constant_term == 0.0
        @test fixed_cost == fixed
    end

    fd, fixed_cost = cost_data([200.0, 1600.0, 200.0])
    @test fd.function_type == "QUADRATIC"
    @test fd.quadratic_term == 0.02
    @test fd.proportional_term == 16.0
    @test fd.constant_term == 0.0
    @test fixed_cost == 200.0
end

@testset "a cost model above degree two throws" begin
    d = Dict{String, Any}(
        "model" => 2, "cost" => [1.0, 1.0, 1.0, 1.0, 0.0], "ncost" => 4,
        "startup" => 0.0, "shutdown" => 0.0,
    )
    @test_throws IS.DataFormatError PFP.make_thermal_cost("g", d, 100.0)
end

@testset "an unsupported cost model throws" begin
    d = Dict{String, Any}(
        "model" => 3, "cost" => [1.0, 0.0], "ncost" => 2, "startup" => 0.0,
        "shutdown" => 0.0,
    )
    @test_throws IS.DataFormatError PFP.make_thermal_cost("g", d, 100.0)
end

@testset "calculate_gen_rating scales by base_conversion, with the p.u.-of-device zero fallback" begin
    @test PFP.calculate_gen_rating(3.0, 4.0, 2.0) ≈ 5.0 * 2.0
    @test (@test_logs (:warn, r"Changing to 1.0") PFP.calculate_gen_rating(
        0.0,
        0.0,
        2.0,
    )) ==
          1.0
end

@testset "MATPOWER ramp_agc is the file's MW/min, on or off the system base" begin
    pm = PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "matpower_ramps.m"))
    sys = PFP.build_openapi_system(pm; power_units = "NATURAL_UNITS")
    gens = collect(PFP.get_components(sys, "ThermalStandard"))
    @test sort([PFP.get_value(g, :base_power) for g in gens]) == [50.0, 100.0]
    for gen in gens
        @test PFP.get_value(gen, :ramp_limits).up ≈ 5.0
        @test PFP.get_value(gen, :ramp_limits).down ≈ 5.0
    end
end

@testset "hydro ramp limits convert with the system base, off the device base" begin
    d = Dict{String, Any}(
        "mbase" => 50.0, "gen_status" => true, "pg" => 0.2, "qg" => 0.0,
        "pmax" => 0.8, "pmin" => 0.0, "qmax" => 0.3, "qmin" => -0.3,
        "ramp_agc" => 0.05,  # 5 MW/min on the 100 MVA system base
    )
    # 5 MW/min, then stated on the generator's own 50 MVA base.
    for (power_units, expected) in (("NATURAL_UNITS", 5.0), ("COMPONENT_BASE", 0.1))
        sys = PFP.OpenAPISystem(100.0; power_units = power_units)
        reg = PFP.get_registry(sys)
        bus = _register_test_bus!(sys)
        PFP.make_hydro_dispatch!(sys, reg, bus, d, "hy1", 100.0)
        PFP.apply_device_base_conversion!(sys)
        hydro = only(PFP.get_components(sys, "HydroDispatch"))
        @test PFP.get_value(hydro, :ramp_limits).up ≈ expected
        @test PFP.get_value(hydro, :ramp_limits).down ≈ expected
    end
end

@testset "calculate_ramp_limit prefers ramp_agc, then ramp_10, then ramp_30, then pmax" begin
    @test PFP.calculate_ramp_limit(Dict("ramp_agc" => 1.0, "pmax" => 9.0), "g") ==
          (up = 1.0, down = 1.0)
    @test PFP.calculate_ramp_limit(Dict("ramp_10" => 2.0, "pmax" => 9.0), "g") ==
          (up = 0.2, down = 0.2)
    @test PFP.calculate_ramp_limit(Dict("ramp_30" => 3.0, "pmax" => 9.0), "g") ==
          (up = 0.1, down = 0.1)
    @test PFP.calculate_ramp_limit(Dict("pmax" => 9.0), "g") == (up = 9.0, down = 9.0)
    @test isnothing(
        (@test_logs (:warn, r"Returning nothing") PFP.calculate_ramp_limit(
        Dict("pmax" => 0.0),
        "g",
    )),
    )
end

@testset "prime_mover_type and thermal_fuel apply PSCB's non-identity aliases" begin
    @test PFP.prime_mover_type("wind") == "WT"
    @test PFP.prime_mover_type("solar") == "PVe"
    @test PFP.prime_mover_type("HY") == "HY"
    @test PFP.thermal_fuel("ng") == "NATURAL_GAS"
    @test PFP.thermal_fuel("OTHER") == "OTHER"
end

@testset "get_generator_type falls back from (fuel, type) to (fuel, nothing)" begin
    for unit_type in ("SOMETHING_UNMAPPED", "ROR", "HYDRO", "HY")
        @test PFP.get_generator_type("HYDRO", unit_type, PFP.GENERATOR_MAPPING_PM) ==
              "HydroDispatch"
    end
    @test PFP.get_generator_type("OTHER", "OT", PFP.GENERATOR_MAPPING_PM) ==
          "ThermalStandard"
    @test_throws IS.DataFormatError PFP.get_generator_type(
        "NOT_A_FUEL",
        "NOT_A_TYPE",
        PFP.GENERATOR_MAPPING_PM,
    )
end

@testset "RenewableDispatch rating applies base_conversion once (mbase != sys_mbase)" begin
    # pmax/qmax are system-base pu: sqrt(0.3^2 + 0.1^2) * 100 = 31.62 MVA. The oracle's
    # double base_conversion (100/50) gave twice that.
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    bus = _register_test_bus!(sys)
    d = Dict{String, Any}(
        "mbase" => 50.0, "gen_status" => true, "pg" => 0.2, "qg" => 0.05,
        "pmax" => 0.3, "pmin" => 0.0, "qmax" => 0.1, "qmin" => -0.1, "type" => "WIND",
    )
    PFP.make_renewable_dispatch!(sys, reg, bus, d, "wind1", 100.0)
    gen = only(PFP.get_components(sys, "RenewableDispatch"))
    @test PFP.get_value(gen, :rating) ≈ sqrt(0.3^2 + 0.1^2) * 100.0
    @test PFP.get_value(gen, :active_power_setpoint) ≈ 20.0
    @test PFP.get_value(gen, :reactive_power_setpoint) ≈ 5.0
    @test isnothing(PFP.get_value(gen, :power_factor_setpoint))
    @test PFP.get_value(gen, :base_power) == 50.0
end

@testset "RenewableDispatch rating above its own base_power is clamped to base_power" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    bus = _register_test_bus!(sys)
    d = Dict{String, Any}(
        "mbase" => 50.0, "gen_status" => true, "pg" => 0.2, "qg" => 0.0,
        "pmax" => 0.6, "pmin" => 0.0, "qmax" => 0.0, "qmin" => 0.0, "type" => "WIND",
    )
    @test_logs (:warn, r"rating is larger than base power") PFP.make_renewable_dispatch!(
        sys, reg, bus, d, "wind1", 100.0)
    gen = only(PFP.get_components(sys, "RenewableDispatch"))
    @test PFP.get_value(gen, :rating) ≈ 50.0  # 60 MVA clamped to mbase
end

@testset "EnergyReservoirStorage: system-pu fields convert with sys_mbase, ps/qs negate" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    bus = _register_test_bus!(sys)
    d = Dict{String, Any}(
        "energy_rating" => 0.5, "energy" => 0.25, "status" => true,
        "thermal_rating" => 0.15, "ps" => 0.02, "charge_rating" => 0.05,
        "discharge_rating" => 0.06, "charge_efficiency" => 0.9,
        "discharge_efficiency" => 0.9, "qs" => 0.01, "qmin" => -0.05, "qmax" => 0.05,
    )
    PFP.make_storage!(sys, reg, bus, d, "bat1", 100.0)
    storage = only(PFP.get_components(sys, "EnergyReservoirStorage"))
    @test PFP.get_value(storage, :base_power) == 100.0
    @test PFP.get_value(storage, :rating) ≈ 15.0  # oracle: 0.15 * 0.15 = 0.0225
    @test PFP.get_value(storage, :storage_capacity) ≈ 50.0
    # ps/qs are system-pu withdrawals; PSY's fields are injections.
    @test PFP.get_value(storage, :active_power_setpoint) ≈ -2.0
    @test PFP.get_value(storage, :reactive_power_setpoint) ≈ -1.0
    @test PFP.get_value(storage, :input_active_power_limits).min == 0.0
    @test PFP.get_value(storage, :input_active_power_limits).max ≈ 5.0
    @test PFP.get_value(storage, :output_active_power_limits).max ≈ 6.0
    @test PFP.get_value(storage, :reactive_power_limits).min ≈ -5.0
    @test PFP.get_value(storage, :reactive_power_limits).max ≈ 5.0
    @test PFP.get_value(storage, :initial_storage_capacity_level) == 0.5
    # A fraction of storage_capacity: no derate means the full [0, 1] band.
    @test PFP.get_value(storage, :storage_level_limits).min == 0.0
    @test PFP.get_value(storage, :storage_level_limits).max == 1.0
    @test PFP.get_value(storage, :prime_mover_type) == "BA"
    @test PFP.get_value(storage, :storage_technology_type) == "OTHER_CHEM"
end

@testset "EnergyReservoirStorage fields are per-unit-on-sys_mbase under COMPONENT_BASE" begin
    # Regression: storage_capacity's quantity (ElectricalEnergy) is only resolvable
    # through `energy_units`' instance-level discriminator. A COMPONENT_BASE pass that
    # treats every instance-dispatched field as "leave untouched" skips this conversion
    # silently instead of erroring. base_power is sys_mbase, so COMPONENT_BASE divides
    # every NATURAL_UNITS value by 100 again: system-pu inputs come back verbatim (ps/qs
    # negated, withdrawal -> injection).
    sys = PFP.OpenAPISystem(100.0; power_units = "COMPONENT_BASE")
    reg = PFP.get_registry(sys)
    bus = _register_test_bus!(sys)
    d = Dict{String, Any}(
        "energy_rating" => 8.0, "energy" => 4.0, "status" => true,
        "thermal_rating" => 0.5, "ps" => 0.6, "charge_rating" => 0.3,
        "discharge_rating" => 0.4, "charge_efficiency" => 0.9,
        "discharge_efficiency" => 0.85, "qs" => 0.1, "qmin" => -0.2, "qmax" => 0.2,
    )
    PFP.make_storage!(sys, reg, bus, d, "bat1", 100.0)
    PFP.apply_device_base_conversion!(sys)
    storage = only(PFP.get_components(sys, "EnergyReservoirStorage"))
    @test PFP.get_value(storage, :base_power) == 100.0
    @test PFP.get_value(storage, :storage_capacity) ≈ d["energy_rating"]
    @test PFP.get_value(storage, :rating) ≈ d["thermal_rating"]
    @test PFP.get_value(storage, :active_power_setpoint) ≈ -0.6
    @test PFP.get_value(storage, :input_active_power_limits).min == 0.0
    @test PFP.get_value(storage, :input_active_power_limits).max ≈ d["charge_rating"]
    @test PFP.get_value(storage, :output_active_power_limits).min == 0.0
    @test PFP.get_value(storage, :output_active_power_limits).max ≈ d["discharge_rating"]
    @test PFP.get_value(storage, :reactive_power_setpoint) ≈ -0.1
    @test PFP.get_value(storage, :reactive_power_limits).min ≈ -d["qmax"]
    @test PFP.get_value(storage, :reactive_power_limits).max ≈ -d["qmin"]
    # Dimensionless / ratio fields: untouched by COMPONENT_BASE either way.
    @test PFP.get_value(storage, :initial_storage_capacity_level) == 0.5
    @test PFP.get_value(storage, :storage_level_limits).min == 0.0
    @test PFP.get_value(storage, :storage_level_limits).max == 1.0
end

@testset "COMPONENT_BASE conversion errors loudly on an unregistered instance-dispatched field" begin
    # Pins the structural guarantee: an instance-level-discriminated field with no verdict in
    # `_DEVICEBASE_INSTANCE_DISPATCHED` must error, not silently fall through unconverted.
    # Every unit selector in the 0.2 schemas has a default, so `power_units` alone resolves
    # each discriminated field and no component reaches this guard through
    # `_devicebase_classification` today. The guard is checked directly, for the schema
    # that adds a selector without a default.
    @test_throws ErrorException PFP._devicebase_instance_dispatched(
        "UnregisteredType",
        :r,
    )
    @test PFP._devicebase_instance_dispatched("TransformerCircuit", :r) == :skip
end

@testset "read_generation! on case5_strg.m builds real EnergyReservoirStorage entries" begin
    pm = PFP.PowerModelsData(joinpath(MATPOWER_DIR, "case5_strg.m"))
    sys = PFP.build_openapi_system(pm)
    data = pm.data
    @test length(PFP.get_components(sys, "EnergyReservoirStorage")) == 2
    for storage in PFP.get_components(sys, "EnergyReservoirStorage")
        d = only(
            v for v in values(data["storage"]) if
            PFP._get_pm_dict_name(v) == PFP.get_value(storage, :name)
        )
        # case5_strg.m (baseMVA 100): energy_rating 100, charge 50, discharge 70,
        # thermal_rating 100, qmin/qmax -50/70, all MW(h) in the file.
        @test PFP.get_value(storage, :base_power) == 100.0
        @test PFP.get_value(storage, :rating) ≈ 100.0
        @test PFP.get_value(storage, :storage_capacity) ≈ 100.0
        @test PFP.get_value(storage, :input_active_power_limits).max ≈ 50.0
        @test PFP.get_value(storage, :output_active_power_limits).max ≈ 70.0
        # Withdrawal bounds [-50, 70] become injection bounds [-70, 50].
        @test PFP.get_value(storage, :reactive_power_limits).min ≈ -70.0
        @test PFP.get_value(storage, :reactive_power_limits).max ≈ 50.0
        @test PFP.get_value(storage, :initial_storage_capacity_level) ≈
              d["energy"] / d["energy_rating"]  # 0.2 / 0.3
    end
end

@testset "hydro, renewable and storage makers carry their pm dict entry's ext" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    bus = _register_test_bus!(sys)
    gen(type, name) = Dict{String, Any}(
        "mbase" => 100.0, "gen_status" => true, "pg" => 5.0, "qg" => 1.0,
        "pmax" => 20.0, "pmin" => 0.0, "qmax" => 10.0, "qmin" => -10.0,
        "type" => type, "ext" => Dict{String, Any}("mRID" => name),
    )
    PFP.make_hydro_dispatch!(sys, reg, bus, gen("ROR", "hy1"), "hy1", 100.0)
    PFP.make_hydro_dispatch!(sys, reg, bus, gen("HYDRO", "hy2"), "hy2", 100.0)
    PFP.make_renewable_dispatch!(sys, reg, bus, gen("WIND", "wind1"), "wind1", 100.0)
    PFP.make_renewable_nondispatch!(sys, reg, bus, gen("RTPV", "pv1"), "pv1", 100.0)
    storage = Dict{String, Any}(
        "energy_rating" => 50.0, "energy" => 25.0, "status" => true,
        "thermal_rating" => 1.0, "ps" => 0.02, "charge_rating" => 0.05,
        "discharge_rating" => 0.05, "charge_efficiency" => 0.9,
        "discharge_efficiency" => 0.9, "qs" => 0.0, "qmin" => -0.05, "qmax" => 0.05,
        "ext" => Dict{String, Any}("mRID" => "bat1"),
    )
    PFP.make_storage!(sys, reg, bus, storage, "bat1", 100.0)

    components = vcat(
        PFP.get_components(sys, "HydroDispatch"),
        PFP.get_components(sys, "RenewableDispatch"),
        PFP.get_components(sys, "RenewableNonDispatch"),
        PFP.get_components(sys, "EnergyReservoirStorage"),
    )
    @test length(components) == 5
    for component in components
        @test PFP.get_ext(sys, PFP.get_value(component, :id)) ==
              Dict{String, Any}("mRID" => PFP.get_value(component, :name))
    end
end

@testset "get_generator_type resolving to EnergyReservoirStorage from \"gen\" is an error, not a skip" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    bus = _register_test_bus!(sys)
    d = Dict{String, Any}("gen_status" => true, "mbase" => 100.0)
    @test_throws IS.DataFormatError PFP._make_generator!(
        Val(:EnergyReservoirStorage),
        sys,
        reg,
        bus,
        d,
        "storage_as_gen",
        100.0,
    )
end

@testset "an unmapped generator type throws" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    bus = _register_test_bus!(sys)
    d = Dict{String, Any}()
    @test_throws IS.DataFormatError PFP._make_generator!(
        Val(:NotARealType),
        sys,
        reg,
        bus,
        d,
        "g",
        100.0,
    )
end

@testset "read_generation! requires a \"gen\" section" begin
    sys = PFP.OpenAPISystem(100.0)
    @test_throws IS.DataFormatError PFP.read_generation!(
        sys,
        PFP.RecordedOutputs("matpower"),
        Dict{String, Any}(),
    )
end

@testset "read_generation! on a source with no \"storage\" section at all does not error" begin
    sys = PFP.OpenAPISystem(100.0)
    reg = PFP.get_registry(sys)
    _register_test_bus!(sys)
    data = Dict{String, Any}("gen" => Dict{String, Any}(), "bus" => Dict{String, Any}())
    PFP.read_generation!(sys, PFP.RecordedOutputs("matpower"), data)
    @test isempty(PFP.get_components(sys, "ThermalStandard"))
end

@testset "a fresh 14-bus document with loads and generators round-trips through PC" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    PFP.PC.validate_document(PFP.get_document(sys))
    path = joinpath(mktempdir(), "fourteen_bus_gen.json")
    PFP.to_json(sys, path)
    doc = PFP.PC.read_document(path)
    @test length(PFP.PC.get_components(doc, "StandardLoad")) == 13
    @test length(PFP.PC.get_components(doc, "ThermalStandard")) == 7
end

@testset "a swing-bus machine carries no active power setpoint, whatever its generator type" begin
    makers = (
        ("ThermalStandard", PFP.make_thermal_generator!, Dict{String, Any}()),
        ("HydroDispatch", PFP.make_hydro_dispatch!, Dict{String, Any}("type" => "ROR")),
        ("RenewableDispatch", PFP.make_renewable_dispatch!,
            Dict{String, Any}("type" => "WIND")),
        ("RenewableNonDispatch", PFP.make_renewable_nondispatch!,
            Dict{String, Any}("type" => "PV")),
    )
    for (type_name, maker, extra) in makers, swing in (true, false)
        sys = PFP.OpenAPISystem(100.0)
        reg = PFP.get_registry(sys)
        bus = _register_test_bus!(sys)
        d = Dict{String, Any}(
            "mbase" => 100.0, "gen_status" => true, "pg" => 0.6, "qg" => 0.1,
            "pmax" => 0.8, "pmin" => 0.0, "qmax" => 0.3, "qmin" => -0.3,
            "swing_bus" => swing,
        )
        merge!(d, extra)
        maker(sys, reg, bus, d, "g1", 100.0)
        gen = only(PFP.get_components(sys, type_name))
        if swing
            @test isnothing(PFP.get_value(gen, :active_power_setpoint))
        else
            @test PFP.get_value(gen, :active_power_setpoint) ≈ 60.0
        end
        @test PFP.get_value(gen, :reactive_power_setpoint) ≈ 10.0
    end
end

@testset "only machines at a type-3 bus lose their active power setpoint" begin
    sys = PFP.build_openapi_system(fourteen_bus_pm_data())
    data = fourteen_bus_pm_data().data
    swing_ids = Set(
        PFP.get_value(_bus_component(sys, n), :id) for (n, b) in data["bus"] if
        b["bus_type"] == 3
    )
    @test !isempty(swing_ids)
    gens = PFP.get_components(sys, "ThermalStandard")
    @test any(g -> PFP.get_value(g, :bus) in swing_ids, gens)
    @test any(g -> !(PFP.get_value(g, :bus) in swing_ids), gens)
    for gen in gens
        if PFP.get_value(gen, :bus) in swing_ids
            @test isnothing(PFP.get_value(gen, :active_power_setpoint))
        else
            d = only(
                v for v in values(data["gen"]) if
                PFP._get_pm_dict_name(v) == PFP.get_value(gen, :name)
            )
            @test PFP.get_value(gen, :active_power_setpoint) ≈
                  d["pg"] * PFP.get_base_power(sys)
        end
    end
end

@testset "an area-slack machine keeps its setpoint, the type-3 machine loses it" begin
    pm_data =
        PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "v35_area_slack_variants.raw"))
    sys = PFP.build_openapi_system(pm_data)
    @test PFP.get_value(_bus_component(sys, 2), :bustype) == "SLACK"
    @test isnothing(
        PFP.get_value(_machine_at(sys, "ThermalStandard", 1),
            :active_power_setpoint),
    )
    @test PFP.get_value(_machine_at(sys, "ThermalStandard", 2), :active_power_setpoint) ≈
          30.0
end

@testset "an out-of-service machine at the type-3 bus keeps its setpoint" begin
    pm = PFP.PowerModelsData(joinpath(@__DIR__, "fixtures", "v35_area_slack_variants.raw"))
    machine = only(g for g in values(pm.data["gen"]) if g["gen_bus"] == 1)
    machine["gen_status"] = 0
    sys = PFP.build_openapi_system(pm)
    @test PFP.get_value(_machine_at(sys, "ThermalStandard", 1), :active_power_setpoint) ≈
          machine["pg"] * PFP.get_base_power(sys)
end

@testset "machines with equal Q limits at the type-3 bus regulate it and have no setpoints" begin
    # REF bus 101 holds two machines with VS 1.0.
    pm = fourteen_bus_pm_data()
    machines = [g for g in values(pm.data["gen"]) if g["gen_bus"] == 101]
    @test length(machines) == 2
    for machine in machines
        machine["qmin"] = 0.5
        machine["qmax"] = 0.5
    end
    sys = PFP.build_openapi_system(pm)
    @test PFP.get_value(_bus_component(sys, 101), :bustype) == "REF"
    @test PFP.get_value(_bus_component(sys, 101), :voltage_setpoint) == 1.0
    bus_id = PFP.get_value(_bus_component(sys, 101), :id)
    gens = [
        g for g in PFP.get_components(sys, "ThermalStandard") if
        PFP.get_value(g, :bus) == bus_id
    ]
    @test length(gens) == 2
    for gen in gens
        @test isnothing(PFP.get_value(gen, :active_power_setpoint))
        @test isnothing(PFP.get_value(gen, :reactive_power_setpoint))
    end
end
