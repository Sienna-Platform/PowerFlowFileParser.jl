# TODO: Reviewers: Is this a correct list of keys to verify?
POWER_MODELS_KEYS = [
    "baseMVA",
    "branch",
    "bus",
    "dcline",
    "gen",
    "load",
    "name",
    "per_unit",
    "shunt",
    "source_type",
    "source_version",
    "storage",
]

voltage_inconsistent_files = ["RTS_GMLC_original.m", "case5_re.m", "case5_re_uc.m"]

@testset "Parse Matpower data files" begin
    files = [x for x in readdir(joinpath(MATPOWER_DIR)) if splitext(x)[2] == ".m"]
    if length(files) == 0
        @error "No test files in the folder"
    end

    for f in files
        @info "Parsing $f..."
        path = joinpath(MATPOWER_DIR, f)

        if f in voltage_inconsistent_files
            continue
        else
            pm_dict = parse_file(path)
        end

        for key in POWER_MODELS_KEYS
            @test haskey(pm_dict, key)
        end
        @info "Successfully parsed $path to PowerModels dict"

        # Verify basic data structure
        @test pm_dict["baseMVA"] > 0.0
        @test length(pm_dict["bus"]) > 0
        @test pm_dict["per_unit"] == true
    end
end

@testset "Parse PowerModelsData from Matpower files" begin
    files = [
        x for x in readdir(MATPOWER_DIR) if
        splitext(x)[2] == ".m"
    ]
    if length(files) == 0
        @error "No test files in the folder"
    end

    for f in files
        @info "Parsing $f..."
        path = joinpath(MATPOWER_DIR, f)

        if f in voltage_inconsistent_files
            continue
        end

        pm_data = PowerModelsData(path)
        @test isa(pm_data, PowerModelsData)
        @test haskey(pm_data.data, "baseMVA")
        @test haskey(pm_data.data, "bus")
        @test haskey(pm_data.data, "gen")
        @info "Successfully parsed $path to PowerModelsData"
    end
end

@testset "Parse Matpower files with voltage inconsistencies" begin
    test_parse = (path) -> begin
        pm_dict = parse_file(path)

        for key in POWER_MODELS_KEYS
            @test haskey(pm_dict, key)
        end
        @info "Successfully parsed $path to PowerModels dict"

        pm_data = PowerModelsData(pm_dict)
        @test isa(pm_data, PowerModelsData)
    end

    for f in voltage_inconsistent_files
        @info "Parsing $f..."
        path = joinpath(BAD_DATA, f)
        # These files may produce warnings or errors during parsing, but should still parse
        test_parse(path)
    end
end

@testset "_make_per_unit!/_make_mixed_units! rescale storage ps/qs" begin
    data = Dict{String, Any}(
        "baseMVA" => 100.0,
        "per_unit" => false,
        "storage" => Dict{String, Any}(
            "1" => Dict{String, Any}("ps" => 20.0, "qs" => -5.0),
        ),
    )
    PFP._make_per_unit!(data, 100.0)
    @test data["storage"]["1"]["ps"] ≈ 0.2
    @test data["storage"]["1"]["qs"] ≈ -0.05
    data["per_unit"] = true
    PFP._make_mixed_units!(data)
    @test data["storage"]["1"]["ps"] ≈ 20.0
    @test data["storage"]["1"]["qs"] ≈ -5.0
end

"""Whether `line` runs between pm buses 1 and 2, in either direction."""
function _line_connects_1_2(sys, line)
    arc_id = PFP.get_value(line, :arc)
    arc = only(a for a in PFP.get_components(sys, "Arc") if PFP.get_value(a, :id) == arc_id)
    bus_number = Dict(
        PFP.get_value(b, :id) => PFP.get_value(b, :number) for
        b in PFP.get_components(sys, "ACBus")
    )
    ends = Set([
        bus_number[PFP.get_value(arc, :from_id)],
        bus_number[PFP.get_value(arc, :to_id)],
    ])
    return ends == Set([1, 2])
end

@testset "Reversing a parallel branch swaps its flows" begin
    path = joinpath(@__DIR__, "fixtures", "matpower_solved_antiparallel.m")
    data = PFP.PowerModelsData(path).data
    # File rows 1 and 2 (MW/MVAr): (f_bus, t_bus, Pf, Qf, Pt, Qt)
    rows = Dict(1 => (1, 2, 25.0, 6.0, -24.6, -5.2), 2 => (2, 1, -15.4, -3.4, 15.5, 3.9))
    pair = [b for b in values(data["branch"]) if b["source_id"][2] in keys(rows)]
    @test length(unique((b["f_bus"], b["t_bus"]) for b in pair)) == 1
    @test count(b -> (b["f_bus"], b["t_bus"]) != rows[b["source_id"][2]][1:2], pair) == 1
    for b in pair
        (f, t, pf, qf, pt, qt) = rows[b["source_id"][2]]
        if (b["f_bus"], b["t_bus"]) == (f, t)
            expected = [pf, qf, pt, qt]
        else
            expected = [pt, qt, pf, qf]
        end
        @test [b["pf"], b["qf"], b["pt"], b["qt"]] ≈ expected ./ 50.0
    end
    # The recorded Line flows are the values at each Line's own from end.
    (sys, rec) = PFP._build_power_flow_case(PFP.PowerModelsData(path))
    from_bus = only(unique(b["f_bus"] for b in pair))
    active = PFP.get_datasets(rec)[("PowerFlowBranchActivePowerFromTo", "Line")]
    line_flows = Set(
        round(v * 50.0; digits = 6) for (id, v) in zip(active.ids, active.values) if
        _line_connects_1_2(
            sys,
            only(l for l in PFP.get_components(sys, "Line") if PFP.get_value(l, :id) == id),
        )
    )
    if from_bus == 1
        @test line_flows == Set([25.0, 15.5])
    else
        @test line_flows == Set([-24.6, -15.4])
    end
end
