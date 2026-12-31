# PowerModels' PIECEWISE_LINEAR / POLYNOMIAL cost
# models already describe a $/hr curve directly (MATPOWER Table B-4), so unlike PTDP's
# table-driven cost.jl there is no fuel-price/heat-rate separation here: a MATPOWER-shaped
# generator cost becomes a `CostCurve`, never an `EnergyInputCurve`.
#
# The schema also gained a level of oneOf wrapping since this file was last written:
# `ThermalGenerationCost`/`HydroGenerationCost.variable_operation_cost` is now
# `ProductionVariableCostCurve` (`Union{CostCurve, EnergyInputCurve}`), and
# `ThermalGenerationCost`/`StorageCost.start_up` is now `ThermalGenerationCostStartUp`/
# `StorageCostStartUp` (`Union{Float64, StartUpStages}`/`Union{Float64,
# StorageCostStartUp2}`) — both plain one-field oneOf wrappers with an auto-generated
# single-arg constructor, so a bare `CostCurve`/`Float64` needs an explicit `T(value)`
# wrap here (this file builds these with a literal kwarg call, not through
# `units.jl`'s `set_value!`, whose `_coerce` would otherwise do this automatically).
# `RenewableGenerationCost`/`LoadCost.variable_operation_cost` stayed plain `CostCurve` —
# not every owner picked up the wrapper, so check each type rather than assuming.
# `CostCurve` itself also gained a `variable_cost_type` discriminator ("COST"), the
# `ProductionVariableCostCurve` counterpart to `EnergyInputCurve`'s own discriminator.

"""The schema's declared `vom_cost` default for `CostCurve`/`EnergyInputCurve`: a zero
linear input-output curve (Core/common.json defs.CostCurve.properties.vom_cost.default).
`vom_cost` is schema-`required`, so every emitted curve must carry it explicitly —
the generated `CostCurve`/`EnergyInputCurve` constructors default it to `nothing`."""
function _zero_vom_cost()
    return PC.InputOutputCurve(;
        curve_type = "INPUT_OUTPUT",
        function_data = PC.InputOutputCurveFunctionData(
            IC.LinearFunctionData(;
                function_type = "LINEAR",
                proportional_term = 0.0,
                constant_term = 0.0,
            ),
        ),
    )
end

"""A `CostCurve` with a zero linear value curve, matching PSCB's `zero(CostCurve)`
(`NaturalUnit`, not `ComponentBaseUnit`) — the fallback for every generator/load type that
has no cost data to read from a PowerModels dict."""
function _zero_cost_curve()
    return PC.CostCurve(;
        power_units = IC.UnitSystem("NATURAL_UNITS"),
        variable_cost_type = "COST",
        value_curve = PC.ValueCurve(
            PC.InputOutputCurve(;
                curve_type = "INPUT_OUTPUT",
                function_data = PC.InputOutputCurveFunctionData(
                    IC.LinearFunctionData(;
                        function_type = "LINEAR",
                        proportional_term = 0.0,
                        constant_term = 0.0,
                    ),
                ),
            ),
        ),
        vom_cost = _zero_vom_cost(),
    )
end

"""
Piecewise-linear cost from the pm dict's alternating (x, \\\$/h) pairs (cost model `1`), with
x per-unit on `sys_mbase` (`_make_per_unit!`); the points are emitted in MW.

Ported from PSCB's PIECEWISE_LINEAR branch: the fixed cost is the y-intercept of the
first segment's slope, and the variable cost is the same points shifted down by that
fixed cost — PSCB's own comment expects a future update to fold the two together
instead of separating them here.
"""
function _piecewise_linear_cost(cost_component::Vector{Float64}, sys_mbase::Float64)
    power_p = [c * sys_mbase for (ix, c) in enumerate(cost_component) if isodd(ix)]
    cost_p = [c for (ix, c) in enumerate(cost_component) if iseven(ix)]
    points = collect(zip(power_p, cost_p))
    (first_x, first_y), (second_x, second_y) = points[1], points[2]
    first_slope = (second_y - first_y) / (second_x - first_x)
    fixed = max(0.0, first_y - first_slope * first_x)
    shifted = [IC.TwoDimensionalFunctionPoint(; x = x, y = y - fixed) for (x, y) in points]
    return IC.PiecewiseLinearData(; function_type = "PIECEWISE_LINEAR", points = shifted),
    fixed
end

"""
Polynomial cost from MATPOWER's coefficients, highest degree first (cost model `2`).

`_make_per_unit!` multiplied the degree-`i` coefficient by `sys_mbase^i`; dividing it back
gives \\\$/h against MW.
Return linear function data if the quadratic coefficient is zero or absent.
If not, return quadratic function data. A degree above two throws.
"""
function _polynomial_cost(gen_name::AbstractString, cost_component::Vector{Float64},
    sys_mbase::Float64)
    coeffs = Dict(
        i => c / sys_mbase^i for
        (i, c) in enumerate(reverse(cost_component[1:(end - 1)]))
    )
    quadratic_degrees = (2, 1, 0)
    if !(keys(coeffs) <= Set(quadratic_degrees))
        throw(
            IS.DataFormatError(
                "$gen_name: can only handle polynomials up to degree two; given coefficients $coeffs",
            ),
        )
    end
    quadratic_term, proportional_term, constant_term =
        (get(coeffs, deg, 0.0) for deg in quadratic_degrees)
    if iszero(quadratic_term)
        return IC.LinearFunctionData(;
            function_type = "LINEAR",
            proportional_term = proportional_term,
            constant_term = constant_term,
        )
    end
    return IC.QuadraticFunctionData(;
        function_type = "QUADRATIC",
        quadratic_term = quadratic_term,
        proportional_term = proportional_term,
        constant_term = constant_term,
    )
end

"""
Thermal generation cost from a MATPOWER-shaped `pm_gen`'s `"model"`/`"cost"` fields.

Model `1` is PIECEWISE_LINEAR, `2` is POLYNOMIAL (MATPOWER manual Table B-4). A generator
carrying neither key gets a zero cost curve, matching PSCB's own fallback (and its
warning). Every cost curve is in natural units: MW on x, \\\$/h on y.
"""
function make_thermal_cost(gen_name::AbstractString, pm_gen::Dict, sys_mbase::Float64)
    if !haskey(pm_gen, "model")
        @warn "Generator cost data not included for Generator: $gen_name"
        return PC.ThermalGenerationCost(;
            cost_type = "THERMAL",
            variable_operation_cost = PC.ProductionVariableCostCurve(_zero_cost_curve()),
            fixed = 0.0,
            start_up = PC.ThermalGenerationCostStartUp(0.0),
            shut_down = 0.0,
        )
    end
    cost_component = Float64.(pm_gen["cost"])
    model = pm_gen["model"]
    if model == 1
        function_data, fixed = _piecewise_linear_cost(cost_component, sys_mbase)
    elseif model == 2
        function_data = _polynomial_cost(gen_name, cost_component, sys_mbase)
        fixed = pm_gen["ncost"] >= 1 ? last(cost_component) : 0.0
    else
        throw(IS.DataFormatError("$gen_name: unsupported generator cost model=$model"))
    end
    return PC.ThermalGenerationCost(;
        cost_type = "THERMAL",
        variable_operation_cost = PC.ProductionVariableCostCurve(
            PC.CostCurve(;
                power_units = IC.UnitSystem("NATURAL_UNITS"),
                variable_cost_type = "COST",
                value_curve = PC.ValueCurve(
                    PC.InputOutputCurve(;
                        curve_type = "INPUT_OUTPUT",
                        function_data = PC.InputOutputCurveFunctionData(function_data),
                    ),
                ),
                vom_cost = _zero_vom_cost(),
            ),
        ),
        fixed = fixed,
        start_up = PC.ThermalGenerationCostStartUp(pm_gen["startup"]),
        shut_down = pm_gen["shutdown"],
    )
end

"""Curtailment cost for a hydro generator: PSCB never derives one from pm data."""
make_hydro_cost() =
    PC.HydroGenerationCost(;
        cost_type = "HYDRO_GEN",
        variable_operation_cost = PC.ProductionVariableCostCurve(_zero_cost_curve()),
        fixed = 0.0,
    )

"""Operating cost for a renewable generator: PSCB never derives one from pm data."""
make_renewable_cost() =
    PC.RenewableGenerationCost(;
        cost_type = "RENEWABLE",
        variable_operation_cost = _zero_cost_curve(),
    )

"""Operating cost for an interruptible load: PSCB never derives one from pm data."""
make_load_cost() =
    PC.LoadCost(;
        cost_type = "LOAD",
        variable_operation_cost = _zero_cost_curve(),
        fixed = 0.0,
    )

"""
The offer curve PowerSystems writes for an unoffered import or export side: a zero
piecewise incremental curve (`PSY.ZERO_OFFER_CURVE`). PowerSystems' `ImportExportCost` holds
piecewise incremental curves only, so any other shape fails its import.
"""
function _zero_offer_curve()
    return PC.CostCurve(;
        power_units = IC.UnitSystem("NATURAL_UNITS"),
        variable_cost_type = "COST",
        value_curve = PC.ValueCurve(
            PC.IncrementalCurve(;
                curve_type = "INCREMENTAL",
                function_data = PC.IncrementalCurveFunctionData(
                    IC.PiecewiseStepData(;
                        function_type = "PIECEWISE_STEP",
                        x_coords = [0.0, 0.0],
                        y_coords = [0.0],
                    ),
                ),
                initial_input = 0.0,
            ),
        ),
        vom_cost = _zero_vom_cost(),
    )
end

"""Operation cost for a `Source`: PowerSystems' default `ImportExportCost`, as it exports it."""
make_source_cost() =
    PO.SourceOperationCost(
        PC.ImportExportCost(;
            cost_type = "IMPORTEXPORT",
            import_offer_curves = _zero_offer_curve(),
            export_offer_curves = _zero_offer_curve(),
            energy_import_weekly_limit = 1.0e6,
            energy_export_weekly_limit = 1.0e6,
        ),
    )
