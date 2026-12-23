@testset "PSSE v31 parsing" begin
    # The fixture is 11BUS_KUNDUR.raw (v33) rewritten with REV 31 and no branch MET field.
    v31 = PowerModelsData(joinpath(@__DIR__, "fixtures", "v31_11bus_kundur.raw")).data
    v33 = PowerModelsData(joinpath(PSSE_RAW_DIR, "11BUS_KUNDUR.raw")).data

    @test v31["source_version"] == "31"
    for key in ("bus", "load", "gen", "branch")
        @test v31[key] == v33[key]
    end
end
