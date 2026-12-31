isdefined(Base, :__precompile__) && __precompile__()

module PowerFlowFileParser

#################################################################################
# Exports

export PowerModelsData
export parse_file
export add_contingencies!
export add_monitored!
export monitor_all_branches!
export OpenAPISystem
export to_json
export build_openapi_system
export write_power_flow_case
export has_solver_settings
export write_solver_settings

#################################################################################
# Imports

import LinearAlgebra
import UUIDs
import DataStructures: SortedDict
import Unicode: normalize
import JSON
import OpenAPI
import InfrastructureCoreOpenAPIModels
import PowerCoreOpenAPIModels
import PowerOperationsOpenAPIModels
import PowerDynamicsOpenAPIModels
const IC = InfrastructureCoreOpenAPIModels
const PC = PowerCoreOpenAPIModels
const PO = PowerOperationsOpenAPIModels
const PD = PowerDynamicsOpenAPIModels

import OpenAPI.Runtime: Absent, ABSENT

import InfrastructureSystems
const IS = InfrastructureSystems

import InfrastructureSystems:
    DataFormatError,
    LinearCurve

#################################################################################
# Includes

include("definitions.jl")
include("power_models_data.jl")
include("im_io.jl")
include("pm_io.jl")
include("openapi/units.jl")
include("openapi/identity.jl")
include("openapi/container.jl")
include("openapi/outputs.jl")
include("openapi/serialize.jl")
include("openapi/topology.jl")
include("openapi/cost.jl")
include("openapi/load.jl")
include("openapi/generation.jl")
include("openapi/dynamics.jl")
include("openapi/branch.jl")
include("openapi/switch_breaker.jl")
include("openapi/dc_branch.jl")
include("openapi/shunt.jl")
include("openapi/attributes.jl")
include("openapi/contingency.jl")
include("openapi/device_base.jl")
include("openapi/build.jl")

#################################################################################

using DocStringExtensions

@template (FUNCTIONS, METHODS) = """
                                 $(TYPEDSIGNATURES)
                                 $(DOCSTRING)
                                 """

#################################################################################

end
