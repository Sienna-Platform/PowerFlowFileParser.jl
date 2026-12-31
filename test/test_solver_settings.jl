"""Write made-up RAW text: header, two titles, `block`, then two buses."""
function _solver_case(block::String; rev::Int = 35, title2::String = "")
    text = """
    @!IC,SBASE,REV,XFRRAT,NXFRAT,BASFRQ
    0, 100.00, $rev, 0, 1, 60.00
    Made-up solver settings case
    $title2
    $(block)@!   I,'NAME', BASKV, IDE,AREA,ZONE,OWNER, VM, VA
    1,'BUSONE', 138.0,3,1,1,1,1.0,0.0,1.1,0.9,1.1,0.9
    2,'BUSTWO', 138.0,1,1,1,1,1.0,0.0,1.1,0.9,1.1,0.9
    0 / END OF BUS DATA, BEGIN LOAD DATA
    Q
    """
    path = joinpath(mktempdir(), "solver.raw")
    write(path, text)
    return path
end

_solver_data(block; kwargs...) =
    PFP.PowerModelsData(_solver_case(block; kwargs...); pm_data_corrections = false)

function _records(block; kwargs...)
    pm = _solver_data(block; kwargs...)
    path = joinpath(mktempdir(), "settings.json")
    @test PFP.write_solver_settings(path, pm) == path
    return JSON.parsefile(path)
end

const SOLVER_BLOCK = """
@! made-up block

GENERAL, THRSHZ=0.0002, PQBRAK= 0.6, BLOWUP =4.0, MaxIsolLvls=3, NEWFIELD=1
GAUSS, ITMX=90, ACCP=, TOL=0.0003
NEWTON, ITMXN=25, ACCN=1.0, TOLN=0.2, DVLIM=0.98, NDVFCT=0.97
ADJUST, ADJTHR=0.004, MXSWIM=9
TYSL, ITMXTY=15
SOLVER, FDNS, ACTAPS=1, AREAIN=0, VARLIM=-1 / trailing comment
FUTURE, A=1
RATING, 1, "RATE1", "SET 1, WITH A COMMA"
"""

@testset "solver settings: v34 and v35 round trip" begin
    expected = Dict(
        "GENERAL" => Dict(
            "THRSHZ" => 0.0002,
            "PQBRAK" => 0.6,
            "BLOWUP" => 4.0,
            "MAXISOLLVLS" => 3,
        ),
        "GAUSS" => Dict("ITMX" => 90, "TOL" => 0.0003),
        "NEWTON" => Dict(
            "ITMXN" => 25,
            "ACCN" => 1.0,
            "TOLN" => 0.2,
            "DVLIM" => 0.98,
            "NDVFCT" => 0.97,
        ),
        "ADJUST" => Dict("ADJTHR" => 0.004, "MXSWIM" => 9),
        "TYSL" => Dict("ITMXTY" => 15),
        "SOLVER" => Dict(
            "METHOD" => "FDNS",
            "ACTAPS" => 1,
            "AREAIN" => 0,
            "VARLIM" => -1,
        ),
    )
    for rev in (34, 35),
        terminator in ("0 / END OF SYSTEM-WIDE DATA, BEGIN BUS DATA\n", "0\n")

        settings = _records(SOLVER_BLOCK * terminator; rev = rev)
        @test settings["records"] == expected
        @test settings["records"]["GAUSS"]["ITMX"] isa Int
        @test settings["source_type"] == "pti"
        @test settings["source_version"] === rev
        @test settings["base_power"] == 100.0
    end
end

@testset "solver settings: title line and missing method" begin
    block = "SOLVER, ACTAPS=1, METHOD_X=2\nGENERAL, THRSHZ=0.1\n0\n"
    settings = _records(block; title2 = "GENERAL, THRSHZ=9.0")
    @test settings["records"] ==
          Dict("SOLVER" => Dict("ACTAPS" => 1), "GENERAL" => Dict("THRSHZ" => 0.1))
    quoted = _records("SOLVER, 'FNSL', ACTAPS=0\n0\n")
    @test quoted["records"]["SOLVER"] == Dict("METHOD" => "FNSL", "ACTAPS" => 0)
end

@testset "solver settings: fixtures" begin
    path = joinpath(@__DIR__, "fixtures", "synthetic_v34_full.raw")
    pm = PFP.PowerModelsData(path)
    @test PFP.has_solver_settings(pm)
    records = pm.data["solver_settings"]
    @test sort!(collect(keys(records))) ==
          ["ADJUST", "GAUSS", "GENERAL", "NEWTON", "SOLVER", "TYSL"]
    @test records["SOLVER"]["METHOD"] == "FNSL"
    @test PFP.build_openapi_system(pm) isa PFP.OpenAPISystem
    imported = PFP.PowerModelsData(path; import_all = true)
    @test imported.data["solver_settings"] == records
end

@testset "solver settings: absent" begin
    no_block = (
        _solver_data("0 / END OF SYSTEM-WIDE DATA, BEGIN BUS DATA\n"),
        _solver_data(""),
        _solver_data("RATING, 1, \"A\", \"B\"\n0\n"),
        _solver_data(""; rev = 33),
        PFP.PowerModelsData(joinpath(MATPOWER_DIR, "case5.m")),
    )
    for pm in no_block
        @test !PFP.has_solver_settings(pm)
        path = joinpath(mktempdir(), "settings.json")
        @test_throws ArgumentError PFP.write_solver_settings(path, pm)
        @test !isfile(path)
    end
end

@testset "solver settings: errors" begin
    for (block, field) in
        (("NEWTON, ITMXN=2.5\n0\n", "ITMXN"), ("GAUSS, TOL=x\n0\n", "TOL"))
        err = try
            _solver_data(block)
        catch e
            e
        end
        @test err isa DataFormatError
        @test occursin(field, err.msg)
    end
    pm = _solver_data("GENERAL, THRSHZ=0.1\n0\n")
    path = joinpath(mktempdir(), "settings.json")
    write(path, "old")
    @test_throws ArgumentError PFP.write_solver_settings(path, pm)
    @test read(path, String) == "old"
    PFP.write_solver_settings(path, pm; force = true)
    @test JSON.parsefile(path)["records"]["GENERAL"]["THRSHZ"] == 0.1
end

@testset "solver settings: write_power_flow_case products" begin
    v35 = _solver_case("GENERAL, THRSHZ=0.0002\n0\n")
    dir = mktempdir()
    PFP.write_power_flow_case(dir, v35)
    @test isfile(joinpath(dir, "outputs.json"))
    @test any(startswith("system-"), readdir(dir))
    @test JSON.parsefile(joinpath(dir, "settings.json"))["records"] ==
          Dict("GENERAL" => Dict("THRSHZ" => 0.0002))
    reader = IS.open_outputs_reader(dir)
    @test only(IS.list_models(reader)) == "model"

    v33 = FOURTEEN_BUS_FIXTURE
    dir = mktempdir()
    @test_logs (:info, r"no solver settings") match_mode = :any PFP.write_power_flow_case(
        dir,
        v33,
    )
    @test isfile(joinpath(dir, "outputs.json"))
    @test any(startswith("system-"), readdir(dir))
    @test !ispath(joinpath(dir, "settings.json"))

    for case in (v35, v33)
        dir = mktempdir()
        write(joinpath(dir, "settings.json"), "old")
        @test_throws ArgumentError PFP.write_power_flow_case(dir, case)
        @test readdir(dir) == ["settings.json"]
        @test read(joinpath(dir, "settings.json"), String) == "old"
    end
end
