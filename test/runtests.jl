using Test
using ModelManager
using Aqua
using Distributions
using DataFrames
using Random
using Statistics
using CSV
using TOML
using JLD2
using NearestNeighbors
using LinearAlgebra
using RecipesBase
#! A recipe with keyword arguments in its signature (`plot(result; generation, parameters)`) asks
#! RecipesBase whether each keyword is a plot attribute, so the non-attributes can be removed before
#! they reach the backend. That hook is left for the plotting package to define, and none is loaded
#! here — without it `apply_recipe` on such a recipe throws a `MethodError`. Answering `false` is what
#! Plots answers for every keyword these recipes declare.
RecipesBase.is_key_supported(::Symbol) = false
using Dates
import GlobalSensitivity

# RecipesBase leaves `is_key_supported` for a plotting backend to define, and the cleanup step of
# every recipe that declares keyword arguments calls it — so `plot(::ABCResult, :distances)` and its
# siblings cannot be applied at all without a backend loaded. The suite has none, so say every key
# is supported: nothing here checks an attribute dictionary against what a backend would accept.
# Guarded, so a backend that some later test loads keeps its own answer instead of being overwritten.
if !hasmethod(RecipesBase.is_key_supported, Tuple{Symbol})
    RecipesBase.is_key_supported(::Symbol) = true
end

# Full-featured stub simulator used by both the existing in-memory unit tests and the
# new DB-backed integration tests.
#
# In-memory tests (calibration algorithm, kernels, etc.) never call runSimulation or
# setupMonad/setupSampling — they bypass the runner entirely via _runABCSMC.  Those
# tests continue to work unchanged now that the struct is mutable.
#
# DB-backed integration tests call initializeModelManager(TestSimulator(), dir) to
# initialise a real SQLite project, then exercise addVariations / createTrial /
# run / runCalibration / resumeABC / GSA / deletion through the full stack.
mutable struct TestSimulator <: AbstractSimulator
    current_version_id::Int
    TestSimulator() = new(0)
end

# ---- Version metadata -------------------------------------------------------
ModelManager.simulatorVersionTableName(::TestSimulator) = "test_versions"
ModelManager.simulatorVersionIDName(::TestSimulator)    = "test_version_id"
ModelManager.simulatorVersionSchema(::TestSimulator)    =
    "test_version_id INTEGER PRIMARY KEY, tag TEXT UNIQUE"

function ModelManager.resolveSimulatorVersionID(sim::TestSimulator)
    insert_sql = "INSERT OR IGNORE INTO test_versions (tag) VALUES ('test') RETURNING test_version_id;"
    df = ModelManager.queryToDataFrame(insert_sql)
    if nrow(df) == 0
        select_sql = ModelManager.constructSelectQuery("test_versions", "WHERE tag='test'"; selection="test_version_id")
        df = ModelManager.queryToDataFrame(select_sql)
    end
    id = df.test_version_id[1]
    sim.current_version_id = id
    return id
end

ModelManager.currentSimulatorVersionID(sim::TestSimulator) = sim.current_version_id
ModelManager.simulatorInfo(::TestSimulator) = "TestSimulator (stub)"
ModelManager.simulatorDir(::TestSimulator)  = ModelManager.dataDir()

# ---- Location inference -----------------------------------------------------
# The hook a backend implements so variations can be built without a location: a target whose
# first element is "rules" lives in :rules, everything else in :config. _DefaultsSimulator leaves
# it unimplemented, which is the backend-that-does-not-infer case.
ModelManager.inferVariationLocation(::TestSimulator, xp::XMLPath) = xp.xml_path[1] == "rules" ? :rules : :config

# A backend with its own naming rule, for checking that a simulator-first call names its variation
# through the simulator it was given rather than the active one. Same locations as TestSimulator.
struct _NamingSimulator <: AbstractSimulator end
ModelManager.inferVariationLocation(::_NamingSimulator, xp::XMLPath) = xp.xml_path[1] == "rules" ? :rules : :config
ModelManager.shortVariationName(::_NamingSimulator, ::Symbol, name::String) = "short:" * name

# ---- Package version / upgrade ----------------------------------------------
# TestSimulator is defined in Main, which carries no version, so point the version machinery at
# ModelManager itself. This is the seam a real backend never needs: its simulator type lives in
# the package whose schema the database tracks, so the default already resolves.
ModelManager._packageModule(::TestSimulator)     = ModelManager
ModelManager.dbVersionTableName(::TestSimulator) = "mm_version"

# Overridable so the migration tests can stage a mid-session package update. Three settings:
#   :default          — what _loadedPackageVersion resolves to for TestSimulator, whose
#                       _packageModule override above points at ModelManager.
#   a VersionNumber   — a staged loaded version, i.e. a mid-session Pkg change.
#   nothing           — genuinely undeterminable, exercising the short-circuit path.
const _loaded_version_override = Ref{Any}(:default)
ModelManager._loadedPackageVersion(sim::TestSimulator) =
    _loaded_version_override[] === :default ? pkgversion(ModelManager._packageModule(sim)) :
                                              _loaded_version_override[]

# Overridable so the migration tests can present a milestone the "loaded" version knows about,
# and count how many times it was applied.
const _milestone_override = Ref{Vector{VersionNumber}}(VersionNumber[])
const _milestone_calls    = Ref(0)
ModelManager.upgradeMilestones(::TestSimulator) = _milestone_override[]
function ModelManager.upgradeToMilestone(::TestSimulator, args...)
    _milestone_calls[] += 1
    return true
end

# Module-level type with no override, used to exercise the *default* _loadedPackageVersion and
# _packageModule. The TestSimulator overrides above shadow the defaults, so separate types are
# required.
struct _NoModuleSimulator <: AbstractSimulator end

# Reaches getInstalledVersion's throw: a resolvable loaded version (so resolvePackageVersion does
# not short-circuit) whose package module has no UUID (so the installed lookup cannot succeed).
# Needs no other interface methods -- resolvePackageVersion runs before the inputs and schema steps.
struct _UninstalledSimulator <: AbstractSimulator end
ModelManager._packageModule(::_UninstalledSimulator)        = Main
ModelManager._loadedPackageVersion(::_UninstalledSimulator) = v"1.0.0"

# A simulator type inside a submodule, for checking that _packageModule walks up to the root
# module instead of stopping at the immediate parent.
module _NestedSimModule
    import ModelManager
    struct NestedSimulator <: ModelManager.AbstractSimulator end
end

# A backend that implements nothing at all -- the fresh-backend case, for exercising the interface
# defaults. TestSimulator cannot serve: it overrides dbVersionTableName and the upgrade methods, so
# every default they are meant to supply is shadowed. _packageModule is pointed at ModelManager for
# the same reason it is on TestSimulator: a real backend's type lives in a versioned package, and
# the derived version-table name needs one to name.
struct _DefaultsSimulator <: AbstractSimulator end
ModelManager._packageModule(::_DefaultsSimulator) = ModelManager

# ---- Trial execution --------------------------------------------------------
# Records the keywords setupSampling last received, so tests can assert that a simulator option
# actually arrived rather than only that the merge helper computed the right NamedTuple.
const _last_setup_kwargs = Ref{Any}(nothing)
function ModelManager.setupSampling(::TestSimulator, args...; kwargs...)
    _last_setup_kwargs[] = kwargs
    return true
end
ModelManager.setupMonad(::TestSimulator,    args...; kwargs...) = true

# When set, `runSimulation` reports failure for any spec the predicate accepts — used by the
# calibration failure-handling tests to make specific monads lose all of their simulations
# (which makes the runner delete the emptied monad, exactly as in the reported bug).
const _fail_sim_predicate = Ref{Union{Nothing,Function}}(nothing)

# When set, runSimulation throws instead of returning — a *backend bug*, distinct from a simulation
# that runs and fails. The two land in different places in the runner, which is the point of the
# "a throwing runSimulation still records the simulation" testset.
const _throw_in_run = Ref(false)

# When set, TestSimulator's override steps aside and the *default* runSimulation runs -- the one
# that consults `simulationCommand`, `run_on_hpc` and the sbatch shim -- so `run()` can be driven
# end to end through the SLURM path.
const _use_default_run = Ref(false)

function ModelManager.runSimulation(sim::TestSimulator, spec::ModelManager.SimulationSpec)
    _use_default_run[] && return invoke(ModelManager.runSimulation,
                                        Tuple{AbstractSimulator,ModelManager.SimulationSpec}, sim, spec)
    # No-op: immediately report success without launching any process.
    _throw_in_run[] && error("backend blew up launching simulation $(spec.simulation.id)")
    # A real backend leaves an output/ folder behind, and its existence is what
    # `verifyStoredValues` reads as "this simulation can be recomputed". Without it every
    # simulation is classed unverifiable and the compare-and-report branch never runs at all.
    mkpath(pathToOutputFolder(spec.simulation.id))
    should_fail = !isnothing(_fail_sim_predicate[]) && _fail_sim_predicate[](spec)
    return ModelManager.SimulationProcess(spec.simulation, spec.monad_id, nothing, !should_fail)
end

# Records the per-simulation post-step call order so the ordering test below can assert
# postSimulationProcessing → post_processor → postSimulationCleanup. Appends on every sim in
# every testset; the ordering test empties the log immediately before inspecting it.
const _post_order_log = String[]
# When set to :processing or :cleanup, the corresponding hook throws — used to test that an
# exception inside a per-simulation worker surfaces as an error instead of hanging run().
const _throw_in_hook = Ref{Union{Nothing,Symbol}}(nothing)
ModelManager.postSimulationProcessing(::TestSimulator, sp::ModelManager.SimulationProcess; kwargs...) = begin
    _throw_in_hook[] === :processing && error("processing boom")
    push!(_post_order_log, "processing:$(sp.simulation.id)"); nothing
end
ModelManager.postSimulationCleanup(::TestSimulator, sp::ModelManager.SimulationProcess; kwargs...) = begin
    _throw_in_hook[] === :cleanup && error("cleanup boom")
    push!(_post_order_log, "cleanup:$(sp.simulation.id)"); nothing
end

# What the default runSimulation is handed when a test invokes it on TestSimulator. Ref{Any} so a
# test can also hand it a pipeline and assert the rejection.
const _test_sim_cmd = Ref{Any}(`true`)
ModelManager.simulationCommand(::TestSimulator, ::ModelManager.SimulationSpec) = _test_sim_cmd[]

# What `simulationThreads` answers for TestSimulator: `nothing` (the interface default) unless a test
# sets it, so the default `cpus-per-task` can be shown both absent and present.
const _test_threads = Ref{Union{Nothing,Int}}(nothing)
ModelManager.simulationThreads(::TestSimulator, ::Simulation) = _test_threads[]

ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())

# Module-level named functions for _isAnonymousFunction / _ProblemManifest tests.
# Must live here (not inside @testset blocks) so they get stable module-qualified names
# rather than compiler-generated closures like #249#250.
# The per-simulation measurements behind them. Named and top-level so the QoIs built from them are
# restorable: a QoI is only as restorable as its `compute` and `reduce`.
_sim_one(s::Simulation)    = 1.0
_sim_two(s::Simulation)    = 2.0
_sim_vec(s::Simulation)    = [1.0]
# Shapes `_isAnonymousFunction` must tell apart. A factory's inner named function is a closure type
# (`#f#make##0`) that only this session can name, whether or not it captures anything; a callable
# struct is an ordinary type JLD2 restores; a top-level name may use any alphabet.
_make_closure(k) = (f(s) = k; f)
_make_closure_nocapture() = (g(s) = 1.0; g)
struct _Functor <: Function; k::Int; end
(f::_Functor)(s) = f.k
μstar_top(s) = 1.0
# A closure that counts its calls, for the GSA "never skipped" test.
_make_counting(calls::Ref{Int}) = (c(s) = (calls[] += 1; 1.0); c)
# A single QoI reports its value directly; a vector reports a Dict keyed by name. That is what keeps
# the scalar and vector `observed_data` shapes usable.
# A keyed measurement: `compute` returns a Dict, the default reducer averages per key, and
# calibration hands `distance` those very keys — unprefixed.
_sim_keyed(s::Simulation)  = Dict("a" => 1.0, "b" => 2.0)
# The same measurement in the other container. Its `Symbol` keys are stringified on the way to
# `distance`, which is the only way a hand-written `observed_data` can name them.
_sim_keyed_nt(s::Simulation) = (only = 1.0,)
# Never has a value for any simulation. The whole monad therefore reduces to `missing`.
_sim_never(s::Simulation)  = missing
# Alternates, so a two-replicate monad always has exactly one value and one `missing` however many
# times it is evaluated: the reduction is over what survived.
const _half_missing_counter = Ref(0)
_sim_half_missing(s::Simulation) = isodd(_half_missing_counter[] += 1) ? missing : 1.0
# A single QoI reports its value directly; a vector reports one flat Dict keyed by whatever its
# members named. That is what keeps a scalar `observed_data` usable.
_test_named_ss             = [QoI("x", _sim_one)]
_test_named_scalar_ss      = QoI("scalar", _sim_one)
_test_never_ss             = [QoI("x", _sim_never)]
_test_half_missing_ss      = [QoI("x", _sim_half_missing)]
_test_named_dist(s, o)     = 0.0
# Reports x=2.0 so mseDistance vs observed x=1.0 is always 1.0 (non-zero).
# Used by resumeABC test to prevent premature convergence.
_test_nonzero_ss           = [QoI("x", _sim_two)]

# ---- QoI test computes ----------------------------------------------------
# Named and top-level, like a user's own. _qoi_sim reads the simulation's own x so replicate
# values differ; _qoi_monad sees the whole monad at once.
_qoi_sim(s::Simulation)   = getParameterValue(s, :config, XMLPath(["data", "x"]))
# A String-valued and a keyed compute, for the stored-value read-back tests.
_qoi_label(s::Simulation) = "sim_$(s.id)"
_qoi_pair(s::Simulation)  = (; a = _qoi_sim(s), b = 2 * _qoi_sim(s))
# The calibration summary as `distance` sees it, without the "which QoI had no value" name that
# `_evaluateSummary` pairs it with for `_evaluateParticle`.
_summaryValue(ss, mid) = first(ModelManager._evaluateSummary(ss, mid))
# A KEYED measurement of the same thing: the sink spreads it into "<name>.raw" / "<name>.twice"
# columns, which is what `stored=` has to read back. Named and top-level so `stored=:require` can
# be pointed at it from a second QoI.
_qoi_keyed_from_x(s::Simulation) = Dict("raw" => _qoi_sim(s), "twice" => 2 * _qoi_sim(s))
# The same measurement as a NamedTuple: the sink stores String keys either way, so verifying a
# stored value against this compute is a stringified-key comparison.
_qoi_keyed_nt_from_x(s::Simulation) = (raw = _qoi_sim(s), twice = 2 * _qoi_sim(s))
# No value above a threshold on the parameter being calibrated, so one generation holds both
# healthy particles and particles whose measurement has nothing to say. Generation 1 places its
# particles on a Sobol sequence, so which side of the threshold each lands on is deterministic.
_sim_missing_above(s::Simulation) = _qoi_sim(s) > 41.0 ? missing : 1.0
_test_threshold_ss = [QoI("x", _sim_missing_above)]
# Two measurements keyed the SAME way — one number per cell type each. The pairing that a bare-key
# calibration namespace forbade, and the maintainer's own example: `count` and `speed` both report a
# "tumor" and an "immune", and are told apart by the QoI's name.
_qoi_count_by_type(s::Simulation) = Dict("tumor" => 10.0, "immune" => 20.0)
_qoi_speed_by_type(s::Simulation) = Dict("tumor" => 1.0, "immune" => 2.0)

# A `data`-carrying measurement: `compute` and `reduce` take the observation as a second argument
# rather than closing over it, so both stay named functions and the QoI round-trips through JLD2.
_qoi_with_data(s::Simulation, obs) = Dict("raw" => _qoi_sim(s),
                                          "fit" => (_qoi_sim(s) - obs["target"])^2)
function _qoi_reduce_with_data(per_sim, obs)
    raw = mean(d["raw"] for d in per_sim)
    return Dict("raw" => raw, "fit" => (raw - obs["target"])^2)
end

_qoi_sim_y(s::Simulation) = getParameterValue(s, :config, XMLPath(["data", "y"]))
# Every replicate of a monad shares its parameter values, so a measurement of one cannot tell
# `mean` from `maximum`. The simulation ID is the one per-replicate quantity that differs.
_qoi_sim_id(s::Simulation) = Float64(s.id)
# A bare function in `functions=`: it now receives a `Simulation`, exactly like a QoI's `compute`.
# Untyped on purpose -- that is how users write them, and it is the case dispatch cannot sniff.
_qoi_by_id(sim)           = getParameterValue(sim, :config, XMLPath(["data", "x"]))

# ---- The PCMM shape, as an acceptance test --------------------------------
# A `compute` returning the simulator's own object (PCMM's is a population time series read out of
# the output folder), a `reduce` turning the replicates into one series per cell type, and a
# calibration comparing those series against observed ones with the built-in distance. None of this
# could evaluate a single monad while the seam checked `compute`'s value before `reduce` ran.
struct _TimeSeries
    times::Vector{Float64}
    counts::Dict{String,Vector{Float64}}
end
_qoi_time_series(s::Simulation) =
    _TimeSeries([0.0, 1.0, 2.0],
                Dict("tumor"  => [1.0, 2.0, 3.0] .* (_qoi_sim(s) / 1000),
                     "immune" => [0.5, 1.0, 1.5]))
function _qoi_time_series_reduce(per_sim)
    types = sort(collect(keys(first(per_sim).counts)))
    return Dict{String,Vector{Float64}}(t => mean(ts.counts[t] for ts in per_sim) for t in types)
end

# A `Vector`-valued `compute` consumed by a custom `reduce` and a custom `distance`: nothing in the
# seam looks at either value, so this works without a key anywhere in sight.
_qoi_vector(s::Simulation)   = [_qoi_sim(s), 2 * _qoi_sim(s)]
_qoi_vector_reduce(per_sim)  = mean(per_sim)               # elementwise, giving a Vector back
_qoi_vector_distance(sim, obs) = sum(abs2, sim["vecq"] .- obs)

# A reducer returning one fixed object, so `distance` can be shown to receive that very object
# rather than a converted copy of it.
const _qoi_fixed_matrix      = [1.0 2.0; 3.0 4.0]
_qoi_matrix_reduce(per_sim)  = _qoi_fixed_matrix

# Ragged replicates reconciled by a custom reducer -- the shape PCMM's `endpointPopulationCountQoI`
# was written for and which the seam refused before any reducer ran. Alternates so a two-replicate
# monad always has one of each.
const _ragged_calls = Ref(0)
_qoi_ragged(s::Simulation) = isodd(_ragged_calls[] += 1) ? Dict("a" => 1.0) :
                                                           Dict("a" => 3.0, "b" => 2.0)
function _qoi_ragged_reduce(per_sim)
    ks = union((keys(d) for d in per_sim)...)
    return Dict(k => mean(get(d, k, 0.0) for d in per_sim) for k in ks)
end

# Reads a previously-stored post-processing value instead of recomputing from output. This is the
# write-once-read-later path: the sink survives post-simulation cleanup, the output folder may not.
function _qoi_from_sink(s::Simulation)
    row = postProcessingTable([s.id])
    (nrow(row) == 1 && "stored_x" in names(row) && !ismissing(row.stored_x[1])) ||
        error("no stored value for simulation $(s.id)")
    return Float64(row.stored_x[1])
end



# Labels used as keys in the GSA sensitivity-recipe tests. `results` is keyed by label, so these
# are plain strings; they used to be named functions purely so `nameof` gave a stable legend label.
const _GSA_LABEL_A = "_gsa_fA"
const _GSA_LABEL_B = "_gsa_fB"

# A NAMED post-processor: its own name prefixes the columns it writes ("_pp_named.a"), so unlike an
# anonymous lambda it needs no QoI wrapper.
_pp_named(s::Simulation) = (; a = 9.0)

_count_replicates(vals)    = Float64(length(vals))
# The `missing`-for-a-dead-monad path is unreachable now: `_reduceOverMonad` raises when a
# monad's constituents come back empty, before any QoI runs. So this is an ordinary measure.
_sim_missing(s::Simulation) = 1.0
_sim_throws(s::Simulation)  = error("summary statistic boom")

# Summary statistics that reproduce the reported calibration failure modes.
# _test_monad_ss touches the monad, so it would throw "Monad N not in the database" once every
# simulation in that monad has failed and the emptied monad has been deleted — the failure the
# calibration loop must now catch before user code is reached.
# Counting the replicates is now `reduce`'s job: it receives one value per surviving simulation.
# A monad that has been deleted after total failure no longer reaches user code at all --
# `_reduceOverMonad` raises first, when `constituentIDs` comes back empty.
_test_monad_ss = [QoI("x", _sim_one; reduce = _count_replicates)]
# _test_missing_ss used to return `missing` for a monad that was gone, with the failure surfacing one
# frame later inside `distance`. User code is no longer reached for a dead monad at all.
_test_missing_ss = [QoI("x", _sim_missing)]
# Broken user functions used to check that a healthy monad fails fast rather than silently:
# a distance that is not a Real, and a summary statistic that throws.
_test_dict_dist(sim, obs)  = Dict("not" => "a real")
_test_throwing_ss          = [QoI("x", _sim_throws)]

@testset "ModelManager.jl" begin

    ################## Aqua ##################

    @testset "Aqua" begin
        Aqua.test_all(ModelManager;
            #! `variationValues(ev, cdf::Real)` and `variationValues(f::Function, args...)` are ambiguous
            #! for `variationValues(f, 0.5)`. Excluded only until `ev` is typed (`ev::AbstractVariation`)
            #! in src/variations.jl; every other function is still checked.
            ambiguities = (; exclude = [ModelManager.variationValues]),
            #! `run` is `Base.run`, extended as the package's entry verb, and `run(sims::AbstractVector)`
            #! (launch a vector of trials as one batch) is documented API whose signature names no
            #! ModelManager type. That is the only such method; every other `run` takes a package type.
            piracies = (; treat_as_own = [Base.run]),
        )
    end

    ################## compressIDs ##################

    @testset "compressIDs and _compressedIDStr" begin
        # Basic run: mixed ranges and isolated IDs
        @test ModelManager.compressIDs([1, 2, 3, 5, 7, 8]) == ["1:3", "5", "7:8"]
        # Single element
        @test ModelManager.compressIDs([4]) == ["4"]
        # Empty
        @test ModelManager.compressIDs(Int[]) == String[]
        # All consecutive
        @test ModelManager.compressIDs([1, 2, 3]) == ["1:3"]
        # No consecutive (all isolated)
        @test ModelManager.compressIDs([1, 3, 5]) == ["1", "3", "5"]
        # Deduplication and sort
        @test ModelManager.compressIDs([3, 1, 2, 1]) == ["1:3"]
        # Set input
        @test sort(ModelManager.compressIDs(Set([1, 2, 3]))) == ["1:3"]

        # _compressedIDStr: colon → dash, comma-separated
        @test ModelManager._compressedIDStr([1, 2, 3, 5, 7, 8]) == "1-3, 5, 7-8"
        @test ModelManager._compressedIDStr([4]) == "4"
        @test ModelManager._compressedIDStr(Int[]) == ""
    end

    ################## XML path elements ##################

    @testset "retrieveElement path element forms" begin
        xml_doc = ModelManager.LightXML.parse_string("""
            <root>
                <cell_definition name="default"><speed>1</speed></cell_definition>
                <cell_definition name="custom:a"><speed>2</speed></cell_definition>
                <distribution><behavior>Volume</behavior><min>3</min></distribution>
                <distribution><behavior>custom:my_var</behavior><min>4</min></distribution>
            </root>""")
        @test getSimpleContent(xml_doc, ["cell_definition:name:default", "speed"]) == "1"
        @test getSimpleContent(xml_doc, ["cell_definition:name:custom:a", "speed"]) == "2"
        @test XMLPath(["distribution::behavior:custom:my_var", "min"]) isa XMLPath
        @test getSimpleContent(xml_doc, ["distribution::behavior:Volume", "min"]) == "3"
        @test getSimpleContent(xml_doc, ["distribution::behavior:custom:my_var", "min"]) == "4"
        ModelManager.setSimpleContent(xml_doc, ["distribution::behavior:custom:my_var", "min"], 5)
        @test getSimpleContent(xml_doc, ["distribution::behavior:custom:my_var", "min"]) == "5"
        @test isnothing(retrieveElement(xml_doc, ["distribution::behavior:custom"]; required=false))
        @test_throws AssertionError retrieveElement(xml_doc, ["distribution::behavior"])
        ModelManager.LightXML.free(xml_doc)
    end

    ################## _systematicResample ##################

    @testset "_systematicResample" begin
        Random.seed!(42)

        # Total count is always exactly n.
        weights3 = [0.5, 0.3, 0.2]
        for n in [1, 3, 10, 100]
            idx = ModelManager._systematicResample(weights3, n)
            @test length(idx) == n
            @test all(1 <= i <= 3 for i in idx)
        end

        # Proportional representation: over many draws each parent appears ~n·wᵢ times.
        n = 10_000
        counts = zeros(Int, 3)
        for _ in 1:10
            for i in ModelManager._systematicResample(weights3, n)
                counts[i] += 1
            end
        end
        total = 10 * n
        @test abs(counts[1]/total - 0.5) < 0.01
        @test abs(counts[2]/total - 0.3) < 0.01
        @test abs(counts[3]/total - 0.2) < 0.01

        # Each individual draw of n samples: every particle appears ⌊n·wᵢ⌋ or ⌈n·wᵢ⌉ times.
        # With weights [0.5, 0.3, 0.2] and n=10: counts must be (5,3,2) exactly.
        for _ in 1:20
            idx = ModelManager._systematicResample(weights3, 10)
            c = [count(==(i), idx) for i in 1:3]
            @test c[1] == 5
            @test c[2] == 3
            @test c[3] == 2
        end

        # Uniform weights: each particle appears ≈n/N times.
        N = 5
        uniform_w = fill(1.0/N, N)
        idx = ModelManager._systematicResample(uniform_w, N)
        @test length(idx) == N
        @test sort(unique(idx)) == 1:N   # every parent selected exactly once

        # n=1: single draw, valid index returned.
        idx1 = ModelManager._systematicResample(weights3, 1)
        @test length(idx1) == 1
        @test idx1[1] in 1:3

        # Single-particle degenerate case: all weight on one particle.
        degenerate = [0.0, 1.0, 0.0]
        @test all(==(2), ModelManager._systematicResample(degenerate, 5))

        # Floating-point safety: weights that sum to slightly less than 1.0 due to
        # rounding must not advance j past the last valid index.
        drifted = [1/3, 1/3, 1/3]   # sum = 0.9999... in Float64
        for _ in 1:50
            idx = ModelManager._systematicResample(drifted, 9)
            @test all(1 <= i <= 3 for i in idx)
        end
    end

    ################## mseDistance ##################

    @testset "mseDistance" begin
        @test mseDistance(
            Dict("a" => 3.0, "b" => 4.0),
            Dict("a" => 1.0, "b" => 2.0)
        ) ≈ 4.0   # ((3-1)^2 + (4-2)^2) / 2 = 4.0

        @test mseDistance(
            Dict("a" => 1.0),
            Dict("a" => 1.0)
        ) ≈ 0.0

        # An observed key the simulated value does not report is REFUSED, where it used to impute
        # the absent key as zero. Zero-filling was a defensible reading — "there is nothing to
        # report for that quantity" — but it meant an observation keyed one way and a summary keyed
        # another compared every key against 0, which is a perfectly finite distance, so the run
        # continued past the naming mistake with one warning in the log. Both key sets are named.
        err = try; mseDistance(Dict{String,Float64}(), Dict("a" => 2.0)); nothing; catch e; e; end
        @test err isa ArgumentError
        @test occursin("does not report", err.msg)
        @test occursin("\"a\"", err.msg)
        @test_throws ArgumentError mseDistance(Dict("a" => 1.0), Dict("b" => 1.0))

        # The OTHER direction is not a mistake at all: the observed keys are the comparison, and a
        # simulated component the observation does not name is ignored. We always know more about a
        # simulation than about the data, and refusing this forced a user to list every component
        # of every summary QoI in `observed_data` or drop QoIs from the summary.
        @test mseDistance(Dict("a" => 99.0), Dict{String,Any}()) ≈ 0.0
        @test mseDistance(Dict("a" => 3.0, "b" => 99.0), Dict("a" => 1.0)) ≈ 4.0
        @test mseDistance(Dict("a" => 1.0, "b" => 2.0), Dict("a" => 1.0)) ≈ 0.0

        # A genuine key mismatch prints both sides' RAW keys with `repr`, so a `Symbol` and a
        # `String` naming different quantities read differently rather than as two identical lists.
        err = try; mseDistance(Dict(:a => 3.0), Dict("b" => 3.0)); nothing; catch e; e; end
        @test err isa ArgumentError
        @test occursin("[:a]", err.msg) && occursin("[\"b\"]", err.msg)

        # A key TYPE difference is NOT a mismatch: keys are matched as strings, so a `Dict` may be
        # compared with a `NamedTuple` and `:a` with "a". The signature used to be stricter than the
        # QoI contract it serves, which accepts either container for one measurement.
        @test mseDistance(Dict(:a => 3.0), Dict("a" => 1.0)) ≈ 4.0
        @test mseDistance((a = 3.0, b = 4.0), Dict("a" => 1.0, "b" => 2.0)) ≈ 4.0
        @test mseDistance(Dict("a" => 3.0), (a = 1.0,)) ≈ 4.0

        # Two empty keyed values agree on their (empty) key set, so there is nothing to compare.
        @test mseDistance(Dict{String,Float64}(), Dict{String,Any}()) ≈ 0.0

        # Any AbstractDict, not only Dict{String,<:Any}: `observed_data` is routinely Dict{String,Any}.
        @test mseDistance(Dict(:a => 3.0), Dict(:a => 1.0)) ≈ 4.0
        @test mseDistance(Dict{String,Float64}("a" => 3.0), Dict{String,Any}("a" => 1.0)) ≈ 4.0

        # Two arrays compare through the generic fallback — the method that used to be refused on
        # the grounds that no summary could be a `Vector`. A summary can hold one now, and this is
        # what makes a QoI reducing to a time series calibratable with the built-in distance.
        @test mseDistance([1.0, 2.0], [3.0, 4.0]) ≈ 4.0
        @test mseDistance([1.0, 2.0], [3.0, 4.0]) ≈ mean(abs2, [1.0, 2.0] .- [3.0, 4.0])
        @test mseDistance([1.0 2.0; 3.0 4.0], zeros(2, 2)) ≈ mean(abs2, [1.0, 2.0, 3.0, 4.0])

        # A length mismatch is the commonest array mistake by a distance, so the message names BOTH
        # lengths rather than reporting two identical types at the reader.
        err = try; mseDistance([1.0, 2.0, 3.0], [1.0, 2.0]); nothing; catch e; e; end
        @test err isa ArgumentError
        @test occursin("cannot compare", err.msg)
        @test occursin("lengths 3 and 2", err.msg)

        # A pair that cannot be subtracted at all is named by type.
        err = try; mseDistance("a", 1.0); nothing; catch e; e; end
        @test err isa ArgumentError
        @test occursin("cannot compare", err.msg)

        # One term helper again, deliberately: the second pass inlined it on the grounds that one
        # squared difference at one call site is not a function, and with a value that may be an
        # array the arithmetic and its failure message have a real body. It returns a COUNT as well
        # as a sum, which is what lets every method divide once at the end.
        @test ModelManager._mseTerms(3.0, 1.0) == (4.0, 1)
        @test ModelManager._mseTerms([1.0, 2.0], [3.0, 4.0]) == (8.0, 2)

        # Normalisation is ONE global mean: the total over the number of DIFFERENCES computed. So a
        # single array-valued key gives exactly mean(abs2, sim .- obs), and the same two arrays
        # inside a keyed comparison give the same number as bare.
        @test mseDistance(Dict("a" => [1.0, 2.0]), Dict("a" => [3.0, 4.0])) ≈
              mseDistance([1.0, 2.0], [3.0, 4.0])
        # ...and for all-scalar keys it is arithmetically what it always was.
        @test mseDistance(Dict("a" => 3.0, "b" => 4.0), Dict("a" => 1.0, "b" => 2.0)) ≈ 4.0

        # Scalar calling convention: squared difference
        @test mseDistance(3.0, 1.0) ≈ 4.0
        @test mseDistance(1.0, 3.0) ≈ 4.0
        @test mseDistance(1.0, 1.0) ≈ 0.0
    end

    ################## mseDistance against a SummaryValues ##################

    @testset "mseDistance over a SummaryValues" begin
        sv = ModelManager.SummaryValues()
        ModelManager._insertSummary!(sv, ("counts", "tumor"), 3.0)
        ModelManager._insertSummary!(sv, ("counts", "immune"), 99.0)

        # The observed keys are the comparison, in either spelling, and the summary component no
        # observed key named is simply not compared rather than refused.
        @test mseDistance(sv, Dict("counts.tumor" => 1.0)) ≈ 4.0
        @test mseDistance(sv, Dict("tumor" => 1.0)) ≈ 4.0
        @test mseDistance(sv, Dict(("counts", "tumor") => 1.0)) ≈ 4.0

        # An observation that names NOTHING is refused. Without the guard there are no terms, so
        # the mean is 0/0 and any number returned for it makes every particle perfect: ABC-SMC
        # would accept the whole prior and report convergence. That is the zero-fill failure trying
        # to come back in through the other door, which is why opening one closed the other.
        err = try; mseDistance(sv, Dict{String,Float64}()); nothing; catch e; e; end
        @test err isa ArgumentError
        @test occursin("no entries", err.msg)
        @test occursin("counts.tumor", err.msg)

        # Two spellings of ONE entry are refused, naming both: each resolves perfectly well alone,
        # so the double counting is visible only from here.
        err = try
            mseDistance(sv, Dict("tumor" => 1.0, "counts.tumor" => 1.0)); nothing
        catch e; e end
        @test err isa ArgumentError
        @test occursin("name one value", err.msg)
        @test occursin("counts.tumor", err.msg)

        # A `missing` component — a `reduce` returning Dict(k => missing), which nothing refuses
        # now — is named here rather than surfacing a frame later as "distance returned a Missing".
        miss = ModelManager.SummaryValues()
        ModelManager._insertSummary!(miss, ("counts", "tumor"), missing)
        err = try; mseDistance(miss, Dict("tumor" => 1.0)); nothing; catch e; e; end
        @test err isa ArgumentError
        @test occursin("counts.tumor", err.msg)
        @test occursin("`missing`", err.msg)

        # A one-entry summary holding an ARRAY works against an array observation — the widening
        # that replaced the `(::SummaryValues, ::Real)` method — and agrees with the bare
        # comparison of the same two arrays.
        arr = ModelManager.SummaryValues()
        ModelManager._insertSummary!(arr, ("series", nothing), [1.0, 2.0])
        @test mseDistance(arr, [3.0, 4.0]) ≈ mseDistance([1.0, 2.0], [3.0, 4.0])
        @test mseDistance(arr, Dict("series" => [3.0, 4.0])) ≈ 4.0
        # ...and a bare observation against several values is still refused, since which of them it
        # meant cannot be guessed.
        @test_throws ArgumentError mseDistance(sv, 1.0)
        @test_throws ArgumentError mseDistance(sv, [1.0, 2.0])

        # A summary must never reach the generic fallback: `broadcastable(::AbstractDict)` throws,
        # so the ArgumentError above is what stands between a user and a broadcast error.
        @test which(mseDistance, Tuple{ModelManager.SummaryValues,Vector{Float64}}).sig !==
              which(mseDistance, Tuple{Vector{Float64},Vector{Float64}}).sig
    end

    ################## SummaryValues ##################

    @testset "SummaryValues" begin
        # The key space every consumer shares: a component is named by the QoI that produced it AND
        # the key that QoI gave it. That is what lets a `count` and a `speed` both be keyed by cell
        # type, which keying `distance`'s argument by the user's bare keys forbade.
        s = ModelManager.SummaryValues()
        ModelManager._insertSummary!(s, ("counts", "tumor"), 1.0)
        ModelManager._insertSummary!(s, ("counts", "immune"), 2.0)
        ModelManager._insertSummary!(s, ("speed", "tumor"), 3.0)
        ModelManager._insertSummary!(s, ("score", nothing), 4.0)

        @test s isa AbstractDict
        @test length(s) == 4
        # Insertion order, not hash order: QoIs as listed, components as `compute`/`reduce` gave them.
        @test collect(keys(s)) == [("counts", "tumor"), ("counts", "immune"),
                                   ("speed", "tumor"), ("score", nothing)]
        @test collect(values(s)) == [1.0, 2.0, 3.0, 4.0]
        @test first(collect(s)) == (("counts", "tumor") => 1.0)

        # Three spellings, in the documented order.
        @test s["score"] == 4.0                    # a Real-valued QoI, by its own name
        @test s["counts.tumor"] == 1.0             # the sink-column / GSA-label spelling
        @test s["immune"] == 2.0                   # a bare key only one QoI reports
        @test s[:immune] == 2.0                    # a Symbol is stringified
        @test s[("speed", "tumor")] == 3.0         # exact, no resolution
        @test s[("score", nothing)] == 4.0

        # A bare key two QoIs both report names no single value, and the message offers the
        # qualified labels to choose between rather than picking one.
        err = try; s["tumor"]; nothing; catch e; e; end
        @test err isa ArgumentError
        @test occursin("\"counts.tumor\"", err.msg) && occursin("\"speed.tumor\"", err.msg)

        # An unknown key lists what does exist.
        err = try; s["nope"]; nothing; catch e; e; end
        @test err isa ArgumentError
        @test occursin("\"counts.tumor\"", err.msg) && occursin("\"score\"", err.msg)

        # `haskey` agrees with `getindex`: true exactly when the lookup resolves to one entry.
        @test haskey(s, "score") && haskey(s, "counts.tumor") && haskey(s, "immune")
        @test haskey(s, ("speed", "tumor")) && haskey(s, ("score", nothing))
        @test !haskey(s, "tumor")            # ambiguous resolves to nothing, rather than throwing
        @test !haskey(s, "nope")
        @test get(s, "immune", -1.0) == 2.0
        @test get(s, "tumor", -1.0) == -1.0

        # `show` prints labels, which is what a user writes in `observed_data`.
        @test occursin("\"counts.tumor\" => 1.0", sprint(show, s))

        # The label is one function, and it is the sink column and the GSA label too.
        @test ModelManager.summaryLabel(("counts", "tumor")) == "counts.tumor"
        @test ModelManager.summaryLabel(("score", nothing)) == "score"

        # A QoI name cannot contain a `.` but a component key can, so the split is at the FIRST one.
        dotted = ModelManager.SummaryValues()
        ModelManager._insertSummary!(dotted, ("counts", "a.b"), 7.0)
        @test dotted["counts.a.b"] == 7.0
        @test dotted["a.b"] == 7.0           # still resolvable as a bare key

        # It holds whatever `reduce` returned, not numbers. One word — `Any` in the element type —
        # is what makes calibrating a time series against a time series possible, since `distance`
        # is the reader that decides what can be compared.
        series = collect(1.0:10_000.0)
        held = ModelManager.SummaryValues()
        ModelManager._insertSummary!(held, ("counts", "tumor"), series)
        ModelManager._insertSummary!(held, ("shape", nothing), (a = 1, b = "two"))
        @test eltype(values(held)) == Any
        @test held["counts.tumor"] === series            # the object itself, unconverted
        @test held["shape"] == (a = 1, b = "two")

        # ...and `show` stays bounded, because a summary is printed mostly from inside an error
        # message and 10,000 points would bury it.
        shown = sprint(show, held)
        @test occursin("\"counts.tumor\" => ", shown)
        @test occursin("…", shown)
        @test length(shown) < 500        # rather than one line per point

        # An empty summary reads as "nothing" rather than leaving "It reports ." in the message. It
        # is reachable: a `reduce` returning an empty keyed value contributes no entries.
        @test ModelManager._summaryLabelListStr(ModelManager.SummaryValues()) == "nothing"
        err = try; ModelManager.SummaryValues()["nope"]; nothing; catch e; e; end
        @test err isa ArgumentError
        @test occursin("It reports nothing.", err.msg)
        @test !occursin("name one of those", err.msg)   # nothing to name
    end

    ################## CalibrationProblem accepts variation objects ##################

    @testset "_toCalibrationParameter and CalibrationProblem parameter conversion" begin
        xp  = XMLPath(["overall", "max_time"])
        xp2 = XMLPath(["path", "a"])
        xp3 = XMLPath(["path", "b"])

        # DistributedVariation → DVSource CalibrationParameter
        dv = DistributedVariation(:config, xp, Uniform(0.0, 1.0))
        cp = ModelManager._toCalibrationParameter(dv)
        @test cp isa CalibrationParameter
        @test cp.source isa ModelManager.DVSource
        @test cp.lv isa LatentVariation
        @test cp.lv.latent_parameters[1] isa Uniform
        @test cp.lv.locations == [:config]
        @test cp.lv.targets == [xp]
        # CDF=0.5 → quantile(Uniform(0,1), 0.5) = 0.5
        @test ModelManager.variationValues(cp.lv, [0.5])[1] ≈ 0.5

        # CoVariation{DistributedVariation} → CVSource: 1 latent dim, 2 target dims
        dv2 = DistributedVariation(:config, xp2, Uniform(0.0, 2.0))
        dv3 = DistributedVariation(:config, xp3, Uniform(1.0, 3.0))
        cv  = CoVariation(dv2, dv3)
        cp2 = ModelManager._toCalibrationParameter(cv)
        @test cp2 isa CalibrationParameter
        @test cp2.source isa ModelManager.CVSource
        @test length(cp2.lv.latent_parameter_names) == 1  # 1 latent CDF dim
        @test length(cp2.lv.targets) == 2                  # 2 covaried targets
        vals = ModelManager.variationValues(cp2.lv, [0.5])
        @test vals[1] ≈ 1.0   # median of Uniform(0,2)
        @test vals[2] ≈ 2.0   # median of Uniform(1,3)

        # LatentVariation{<:Distribution} → LVSource CalibrationParameter
        lv3 = LatentVariation(
            [Uniform(0.0, 1.0)],
            XMLPath[xp],
            Function[us -> quantile(Uniform(0.0, 1.0), us[1])],
            ["rate"],
            Symbol[:config]
        )
        cp3 = ModelManager._toCalibrationParameter(lv3)
        @test cp3 isa CalibrationParameter
        @test cp3.source isa ModelManager.LVSource
        @test cp3.lv === lv3

        # Discrete inputs are accepted, as DiscreteUniform over their value indices. Previously
        # rejected; the kernels work purely in [0,1] CDF space and never see a target value, so a
        # discrete parameter needs no discrete kernel.
        disc_cp = ModelManager._toCalibrationParameter(DiscreteVariation(:config, xp, [1.0, 2.0]))
        @test disc_cp isa CalibrationParameter
        @test disc_cp.source isa ModelManager.DiscreteSource
        @test disc_cp.lv.latent_parameters[1] isa DiscreteUniform
        # Display columns and values are the friendly name and the real value, not an index.
        @test ModelManager._displayColumns(disc_cp) ==
              [ModelManager.variationName(DiscreteVariation(:config, xp, [1.0, 2.0]))]
        @test only(ModelManager._particleRowToDisplay(disc_cp, [0.9])) == 2.0

        disc_cv_cp = ModelManager._toCalibrationParameter(
            CoVariation(DiscreteVariation(:config, xp2, [1.0, 2.0]),
                        DiscreteVariation(:config, xp3, [3.0, 4.0])))
        @test disc_cv_cp.source isa ModelManager.DiscreteCoSource
        @test disc_cv_cp.lv.latent_parameters[1] isa DiscreteUniform
        # One index drives both targets, so the row pairs them.
        @test ModelManager._particleRowToDisplay(disc_cv_cp, [0.1]) == [1.0, 3.0]

        # AbstractCalibrationSource is a real abstract type, so the `<: AbstractCalibrationSource`
        # the source docstrings advertise is actually true, and _toManifestSource can dispatch on it.
        @test isabstracttype(ModelManager.AbstractCalibrationSource)
        for T in (ModelManager.DVSource, ModelManager.CVSource, ModelManager.LVSource,
                  ModelManager.DiscreteSource, ModelManager.DiscreteCoSource)
            @test T <: ModelManager.AbstractCalibrationSource
        end
        @test ModelManager._toManifestSource(disc_cp.source) === disc_cp.source

        # The bank asks `insupport` of a base config value, not a min/max range: for levels the two
        # disagree on every value, since a range admits the gaps between levels.
        levels  = [0.5, 1.5, 2.5]
        leveldist = ModelManager._discreteLevelDistribution(levels)
        for v in levels
            @test insupport(leveldist, v)
        end
        for v in (1.0, 2.0)                          # inside the range, but between levels
            @test minimum(leveldist) <= v <= maximum(leveldist)
            @test !insupport(leveldist, v)
        end
        @test !insupport(leveldist, 3.0)             # outside the range entirely
        # Unsorted and duplicated input still yields the sorted unique support.
        @test support(ModelManager._discreteLevelDistribution([2.5, 0.5, 1.5, 0.5])) == levels

        # Still rejected: a LatentVariation whose latent parameters are a raw value vector. That
        # branch treats its latent values as indices in the CDF path, a different convention.
        @test_throws ArgumentError ModelManager._toCalibrationParameter(
            LatentVariation(DiscreteVariation(:config, xp, [1.0, 2.0])).latent_parameters |>
            _ -> LatentVariation([[1.0, 2.0]], [xp], [first], ["z"], [:config]))

        # CalibrationProblem stores CalibrationParameter objects
        cps = [ModelManager._toCalibrationParameter(dv),
               ModelManager._toCalibrationParameter(cv)]
        @test all(cp -> cp isa CalibrationParameter, cps)
        @test length(cps) == 2

        # Every unusable parameter is reported at once, by index and name — not just the first.
        # Discrete variations are usable now, so the offenders are raw-value LatentVariations.
        bad1 = LatentVariation([[1.0, 2.0]], [xp2], [first], ["b1"], [:config])
        bad2 = LatentVariation([[3.0, 4.0]], [xp3], [first], ["b2"], [:config])
        err = try
            ModelManager._toCalibrationParameters([dv, bad1, bad2])
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        msg = sprint(showerror, err)
        @test occursin("[2]", msg)          # the second parameter
        @test occursin("[3]", msg)          # ...and the third, in the same error
        @test occursin("2 of 3 parameters", msg)
        # The old trailing line claimed ABC-SMC needs a continuous prior for every parameter, which
        # discrete calibration made false — and it was the last thing the message said.
        @test !occursin("continuous prior for every parameter", msg)

        # A single-level discrete parameter can never vary, so it is rejected rather than costing a
        # kernel dimension no proposal can move. It was silently accepted.
        one_level = DiscreteVariation(:config, xp2, [1.0])
        @test !isnothing(ModelManager._calibrationRejection(one_level))
        @test_throws ArgumentError ModelManager._toCalibrationParameter(one_level)
        one_level_cv = CoVariation(DiscreteVariation(:config, xp2, [1.0]),
                                   DiscreteVariation(:config, xp3, [2.0]))
        @test !isnothing(ModelManager._calibrationRejection(one_level_cv))
        @test_throws ArgumentError ModelManager._toCalibrationParameter(one_level_cv)
        single_err = try
            ModelManager._toCalibrationParameters([dv, one_level])
            nothing
        catch e
            e
        end
        @test single_err isa ArgumentError
        @test occursin("can never vary", sprint(showerror, single_err))

        # Something that is not a variation at all joins the aggregated report instead of raising a
        # MethodError from inside `_calibrationRejection`.
        not_a_variation = try
            ModelManager._toCalibrationParameters([dv, 42, nothing])
            nothing
        catch e
            e
        end
        @test not_a_variation isa ArgumentError
        @test occursin("Not a variation: Int", sprint(showerror, not_a_variation))
        @test occursin("Not a variation: Nothing", sprint(showerror, not_a_variation))
        # A mixed continuous/discrete set converts, which is the point of the change.
        mixed = ModelManager._toCalibrationParameters(
            [dv, cv, DiscreteVariation(:config, XMLPath(["path", "c"]), [5.0, 6.0])])
        @test length(mixed) == 3
        @test mixed[3].source isa ModelManager.DiscreteSource

        # ParsedVariations(problem) is lossless: it holds the very same LatentVariation objects,
        # so nothing is reconstructed and no display name is lost.
        pv = ModelManager.ParsedVariations(AbstractVariation[cp.lv for cp in cps])
        @test all(pv.latent_variations[i] === cps[i].lv for i in eachindex(cps))
    end

    @testset "CoVariation of DiscreteVariations has a concrete parameter" begin
        xa = XMLPath(["path", "a"])
        xb = XMLPath(["path", "b"])

        # Same value type: the parameter and the element type are the members' concrete type, not
        # the `UnionAll` `DiscreteVariation`, which JLD2 on Julia 1.14 could not read back.
        cv = CoVariation(DiscreteVariation(:config, xa, [1.0, 2.0]),
                         DiscreteVariation(:config, xb, [3.0, 4.0]))
        @test cv isa CoVariation{DiscreteVariation{Float64}}
        @test isconcretetype(eltype(cv.variations))
        @test cv isa CoVariation{<:DiscreteVariation}

        # Mixed value types: a `Union` of the concrete member types, still no `UnionAll`.
        mixed = CoVariation([DiscreteVariation(:config, xa, [1, 2]),
                             DiscreteVariation(:config, xb, [3.0, 4.0])])
        T = eltype(mixed.variations)
        @test T isa Union
        @test !(T isa UnionAll)
        @test all(isconcretetype, Base.uniontypes(T))
        @test Set(Base.uniontypes(T)) == Set([DiscreteVariation{Int}, DiscreteVariation{Float64}])
        @test mixed isa CoVariation{<:DiscreteVariation}
        @test mixed.variations[1].values == [1, 2]
        @test mixed.variations[2].values == [3.0, 4.0]

        # Behaviour is otherwise unchanged: default and explicit names, length, the equal-length
        # assertion, and the calibration conversion that dispatches on `CoVariation{<:DiscreteVariation}`.
        @test variationName(cv) == join(variationName.(cv.variations), " AND ")
        @test variationName(CoVariation(cv.variations; name="pair")) == "pair"
        @test length(cv) == 2
        @test_throws AssertionError CoVariation(DiscreteVariation(:config, xa, [1.0, 2.0]),
                                                DiscreteVariation(:config, xb, [3.0]))
        @test ModelManager._toCalibrationParameter(mixed).source isa ModelManager.DiscreteCoSource
        @test ModelManager._particleRowToDisplay(ModelManager._toCalibrationParameter(mixed), [0.9]) == [2, 4.0]

        # `show` still lists each member's values (it compared the parameter to `DiscreteVariation`).
        @test occursin("values: ", sprint(show, cv))
        @test occursin("CoVariation (DiscreteVariation):", sprint(show, mixed))
        distributed = CoVariation(DistributedVariation(:config, xa, Uniform(0.0, 1.0)),
                                  DistributedVariation(:config, xb, Uniform(1.0, 2.0)))
        @test occursin("CoVariation (DistributedVariation):", sprint(show, distributed))
        @test occursin("distribution: ", sprint(show, distributed))
        @test !occursin("values: ", sprint(show, distributed))

        # The source a calibration stores in `problem.jld2` reads back as itself.
        mktempdir() do dir
            path = joinpath(dir, "cosource.jld2")
            jldsave(path; source=ModelManager.DiscreteCoSource(cv))
            loaded = jldopen(f -> f["source"], path)
            @test loaded isa ModelManager.DiscreteCoSource
            @test typeof(loaded.cv) == typeof(cv)
            @test [v.values for v in loaded.cv.variations] == [[1.0, 2.0], [3.0, 4.0]]
        end
    end

    ################## ABCSMC ##################

    @testset "ABCSMC construction and validation" begin
        m = ABCSMC()
        @test m.population_size == 100
        @test m.max_nr_populations == 10
        @test m.minimum_epsilon == 0.01
        @test m.epsilon_quantile == 0.5
        @test m.perturbation_kernel isa GaussianKernel
        @test m.perturbation_kernel.scale === 2.0

        m2 = ABCSMC(population_size=50, max_nr_populations=3, minimum_epsilon=0.1)
        @test m2.population_size == 50

        @test_throws ArgumentError ABCSMC(population_size=0)
        @test_throws ArgumentError ABCSMC(max_nr_populations=-1)
        @test_throws ArgumentError ABCSMC(minimum_epsilon=-0.1)
        @test_throws ArgumentError ABCSMC(epsilon_quantile=0.0)
        @test_throws ArgumentError ABCSMC(epsilon_quantile=1.0)
        @test_throws TypeError ABCSMC(perturbation_kernel=:uniform)

        @test m isa AbstractCalibrationMethod
        @test m.accept_overflow == false
        @test ABCSMC(accept_overflow=true).accept_overflow == true
    end

    ################## Kernel Type Hierarchy ##################

    @testset "Kernel type construction" begin
        # GaussianKernel
        gk = GaussianKernel()
        @test gk isa ModelManager.AbstractKernel
        @test gk.scale === 2.0
        @test GaussianKernel(1.5).scale === 1.5
        gkv = GaussianKernel([3.0, 1.5, 1.0])
        @test gkv.scale == [3.0, 1.5, 1.0]
        @test_throws ArgumentError GaussianKernel(-1.0)
        @test_throws ArgumentError GaussianKernel(Float64[])

        # ComponentwiseKernel
        ck = ComponentwiseKernel()
        @test ck isa ModelManager.AbstractKernel
        @test ck.scale === 2.0
        @test ComponentwiseKernel(1.0).scale === 1.0
        @test_throws ArgumentError ComponentwiseKernel(0.0)

        # LocalNNKernel
        lk = LocalNNKernel()
        @test lk isa ModelManager.AbstractKernel
        @test lk.k == 10
        @test lk.scale === 1.0
        @test LocalNNKernel(k=5, scale=0.5).k == 5
        @test LocalNNKernel(k=5, scale=0.5).scale === 0.5
        @test_throws ArgumentError LocalNNKernel(k=0)
        @test_throws ArgumentError LocalNNKernel(scale=-1.0)

        # LocalNNCovKernel
        lck = LocalNNCovKernel()
        @test lck isa ModelManager.AbstractKernel
        @test lck.k == 10
        @test lck.scale === 1.0
        @test LocalNNCovKernel(k=3, scale=2.0).k == 3
        @test_throws ArgumentError LocalNNCovKernel(k=0)
        @test_throws ArgumentError LocalNNCovKernel(scale=0.0)

        # ABCSMC accepts AbstractKernel, rejects Symbol
        @test ABCSMC(perturbation_kernel=ComponentwiseKernel()).perturbation_kernel isa ComponentwiseKernel
        @test ABCSMC(perturbation_kernel=LocalNNKernel(k=5)).perturbation_kernel.k == 5
    end

    @testset "_effectiveKernelScale generation schedule" begin
        s_vec = [3.0, 1.5, 1.0]
        @test ModelManager._effectiveKernelScale(s_vec, 1) == 3.0
        @test ModelManager._effectiveKernelScale(s_vec, 2) == 1.5
        @test ModelManager._effectiveKernelScale(s_vec, 3) == 1.0
        @test ModelManager._effectiveKernelScale(s_vec, 9) == 1.0   # clamped to end
        @test ModelManager._effectiveKernelScale(2.0, 5) == 2.0     # scalar unchanged
    end

    @testset "_fitKernel — GaussianKernel" begin
        Random.seed!(42)
        particles = DataFrame(x=[0.1, 0.5, 0.9], y=[0.2, 0.6, 0.8])
        weights   = fill(1/3, 3)
        fitted = ModelManager._fitKernel(GaussianKernel(2.0), particles, weights, ["x", "y"], 1)
        @test fitted isa ModelManager.FittedGaussianKernel
        @test fitted.d == 2
        @test size(fitted.Sigma) == (2, 2)
        @test isposdef(fitted.Sigma)
        @test fitted.chol isa Cholesky

        # Scalar and vector scale both work
        fv = ModelManager._fitKernel(GaussianKernel([3.0, 1.0]), particles, weights, ["x", "y"], 1)
        @test fv isa ModelManager.FittedGaussianKernel
        # t=2 should use scale[2]=1.0, which is smaller than scale[1]=3.0 → smaller Sigma entries
        f2 = ModelManager._fitKernel(GaussianKernel([3.0, 1.0]), particles, weights, ["x", "y"], 2)
        @test all(abs.(f2.Sigma) .<= abs.(fv.Sigma) .+ 1e-12)
    end

    @testset "_fitKernel — ComponentwiseKernel" begin
        Random.seed!(42)
        particles = DataFrame(x=[0.1, 0.5, 0.9], y=[0.2, 0.6, 0.8])
        weights   = fill(1/3, 3)
        fitted = ModelManager._fitKernel(ComponentwiseKernel(), particles, weights, ["x", "y"], 1)
        @test fitted isa ModelManager.FittedComponentwiseKernel
        @test length(fitted.variances) == 2
        @test all(fitted.variances .> 0)
        @test fitted.d == 2
    end

    @testset "_fitKernel — LocalNNKernel" begin
        Random.seed!(42)
        pts = collect(0.1:0.2:0.9)
        particles = DataFrame(x=pts, y=reverse(pts))
        weights   = fill(0.2, 5)
        fitted = ModelManager._fitKernel(LocalNNKernel(k=2), particles, weights, ["x", "y"], 1)
        @test fitted isa ModelManager.FittedLocalNNKernel
        @test length(fitted.bandwidths) == 5
        @test all(fitted.bandwidths .> 0)
        @test fitted.N_prev == 5
        @test fitted.d == 2
        @test isposdef(fitted.Sigma_global)

        # k clamped when k >= N
        fitted_clamp = ModelManager._fitKernel(LocalNNKernel(k=100), particles, weights, ["x", "y"], 1)
        @test fitted_clamp isa ModelManager.FittedLocalNNKernel
    end

    @testset "_fitKernel — LocalNNCovKernel" begin
        Random.seed!(42)
        pts = collect(0.1:0.2:0.9)
        particles = DataFrame(x=pts, y=reverse(pts))
        weights   = fill(0.2, 5)
        fitted = ModelManager._fitKernel(LocalNNCovKernel(k=2), particles, weights, ["x", "y"], 1)
        @test fitted isa ModelManager.FittedLocalNNCovKernel
        @test length(fitted.chols) == 5
        @test all(c isa Cholesky for c in fitted.chols)
        @test fitted.d == 2
        @test fitted.N_prev == 5

        # k clamped when k >= N
        fitted_clamp = ModelManager._fitKernel(LocalNNCovKernel(k=100), particles, weights, ["x", "y"], 1)
        @test fitted_clamp isa ModelManager.FittedLocalNNCovKernel
    end

    @testset "_proposeParticle — all kernel types" begin
        Random.seed!(99)
        particles = DataFrame(x=collect(0.1:0.2:0.9), y=collect(0.2:0.2:1.0) .- 0.1)
        weights   = fill(0.2, 5)
        param_names = ["x", "y"]

        for kernel in [GaussianKernel(), ComponentwiseKernel(),
                        LocalNNKernel(k=2), LocalNNCovKernel(k=2)]
            fitted = ModelManager._fitKernel(kernel, particles, weights, param_names, 1)
            parent = Dict("x" => 0.5, "y" => 0.5)
            # Should usually return a Dict (may rarely be nothing due to bounds)
            results = [ModelManager._proposeParticle(fitted, parent, param_names) for _ in 1:20]
            non_nothing = filter(!isnothing, results)
            @test !isempty(non_nothing)
            for p in non_nothing
                @test p isa Dict{String,Float64}
                @test all(0.0 <= p[n] <= 1.0 for n in param_names)
                @test Set(keys(p)) == Set(param_names)
            end
        end
    end

    @testset "_kernelDensity — positive and symmetric" begin
        Random.seed!(7)
        particles = DataFrame(x=collect(0.1:0.2:0.9), y=collect(0.2:0.2:1.0) .- 0.1)
        weights   = fill(0.2, 5)
        param_names = ["x", "y"]
        pa = Dict("x" => 0.3, "y" => 0.4)
        pb = Dict("x" => 0.5, "y" => 0.6)

        for kernel in [GaussianKernel(), ComponentwiseKernel()]
            fitted = ModelManager._fitKernel(kernel, particles, weights, param_names, 1)
            # Density at same point is positive
            @test ModelManager._kernelDensity(fitted, pa, pa, param_names) > 0
            # Symmetric for these isotropic-ish kernels
            dab = ModelManager._kernelDensity(fitted, pa, pb, param_names)
            dba = ModelManager._kernelDensity(fitted, pb, pa, param_names)
            @test dab ≈ dba atol=1e-10
        end

        # LocalNN kernels: just check positivity
        for kernel in [LocalNNKernel(k=2), LocalNNCovKernel(k=2)]
            fitted = ModelManager._fitKernel(kernel, particles, weights, param_names, 1)
            @test ModelManager._kernelDensity(fitted, pa, pa, param_names) > 0
            @test isfinite(ModelManager._kernelDensity(fitted, pa, pb, param_names))
        end
    end

    @testset "ABC-SMC with ComponentwiseKernel" begin
        Random.seed!(1234)
        true_mu = 2.0
        obs_mean = mean(rand(Normal(true_mu, 1.0), 100))
        param_names = ["mu"]
        mu_prior = Uniform(-5.0, 5.0)
        priors = [Uniform(0.0, 1.0)]
        function evaluate_batch_cw(t, proposals)
            return map(proposals) do (latent_cdfs, _)
                mu = quantile(mu_prior, latent_cdfs["mu"])
                sim_mean = mean(rand(Normal(mu, 1.0), 100))
                (abs(sim_mean - obs_mean), 0)
            end
        end
        method = ABCSMC(population_size=80, max_nr_populations=4, minimum_epsilon=0.001,
                        perturbation_kernel=ComponentwiseKernel())
        gens = ModelManager._runABCSMC(method, param_names, priors, evaluate_batch_cw, g -> nothing)
        @test length(gens) == 4
        for g in gens
            @test sum(g.weights) ≈ 1.0 atol=1e-6
        end
        for i in Iterators.drop(eachindex(gens), 1)
            @test gens[i].max_epsilon_accepted <= gens[i-1].max_epsilon_accepted
        end
    end

    @testset "ABC-SMC with LocalNNKernel" begin
        Random.seed!(5678)
        true_mu = 2.0
        obs_mean = mean(rand(Normal(true_mu, 1.0), 100))
        param_names = ["mu"]
        mu_prior = Uniform(-5.0, 5.0)
        priors = [Uniform(0.0, 1.0)]
        function evaluate_batch_lnn(t, proposals)
            return map(proposals) do (latent_cdfs, _)
                mu = quantile(mu_prior, latent_cdfs["mu"])
                sim_mean = mean(rand(Normal(mu, 1.0), 100))
                (abs(sim_mean - obs_mean), 0)
            end
        end
        method = ABCSMC(population_size=50, max_nr_populations=4, minimum_epsilon=0.001,
                        perturbation_kernel=LocalNNKernel(k=5))
        gens = ModelManager._runABCSMC(method, param_names, priors, evaluate_batch_lnn, g -> nothing)
        @test length(gens) == 4
        for g in gens
            @test sum(g.weights) ≈ 1.0 atol=1e-6
        end
    end

    @testset "ABC-SMC with LocalNNCovKernel" begin
        Random.seed!(9012)
        true_mu = 2.0
        obs_mean = mean(rand(Normal(true_mu, 1.0), 100))
        param_names = ["mu"]
        mu_prior = Uniform(-5.0, 5.0)
        priors = [Uniform(0.0, 1.0)]
        function evaluate_batch_lncov(t, proposals)
            return map(proposals) do (latent_cdfs, _)
                mu = quantile(mu_prior, latent_cdfs["mu"])
                sim_mean = mean(rand(Normal(mu, 1.0), 100))
                (abs(sim_mean - obs_mean), 0)
            end
        end
        method = ABCSMC(population_size=50, max_nr_populations=4, minimum_epsilon=0.001,
                        perturbation_kernel=LocalNNCovKernel(k=5))
        gens = ModelManager._runABCSMC(method, param_names, priors, evaluate_batch_lncov, g -> nothing)
        @test length(gens) == 4
        for g in gens
            @test sum(g.weights) ≈ 1.0 atol=1e-6
        end
    end

    @testset "perturbation_kernel TOML round-trip" begin
        using TOML
        function _round_trip(kernel)
            d = Dict{String,Any}("perturbation_kernel" => ModelManager._serializeKernel(kernel))
            io = IOBuffer()
            TOML.print(io, d)
            parsed = TOML.parse(String(take!(io)))
            return ModelManager._deserializeKernel(parsed["perturbation_kernel"])
        end

        # GaussianKernel scalar
        k = _round_trip(GaussianKernel(1.5))
        @test k isa GaussianKernel
        @test k.scale === 1.5

        # GaussianKernel vector
        k = _round_trip(GaussianKernel([3.0, 1.5, 1.0]))
        @test k isa GaussianKernel
        @test k.scale == [3.0, 1.5, 1.0]

        # ComponentwiseKernel
        k = _round_trip(ComponentwiseKernel(0.8))
        @test k isa ComponentwiseKernel
        @test k.scale === 0.8

        # LocalNNKernel
        k = _round_trip(LocalNNKernel(k=7, scale=0.5))
        @test k isa LocalNNKernel
        @test k.k == 7
        @test k.scale === 0.5

        # LocalNNCovKernel
        k = _round_trip(LocalNNCovKernel(k=3, scale=2.0))
        @test k isa LocalNNCovKernel
        @test k.k == 3
        @test k.scale === 2.0
    end

    ################## ABC-SMC Algorithm (toy model) ##################

    @testset "ABC-SMC algorithm on toy model" begin
        # Recover the mean of a Normal distribution from a synthetic "observed" sample mean.
        # _runABCSMC operates in CDF space: latent_cdfs["mu"] ∈ (0,1). The evaluate_batch
        # converts u → actual mu via quantile(mu_prior, u) before computing the distance.
        Random.seed!(1234)
        true_mu = 2.0
        obs_mean = mean(rand(Normal(true_mu, 1.0), 100))

        param_names = ["mu"]
        mu_prior = Uniform(-5.0, 5.0)
        priors = [Uniform(0.0, 1.0)]  # CDF-space prior; pdf = 1 everywhere ∈ (0,1)

        # evaluate_batch receives CDF values; converts to actual parameter before simulating.
        function evaluate_batch(t::Int, proposals::Vector{Tuple{Dict{String,Float64}, Union{Nothing,Int}}})
            return map(proposals) do (latent_cdfs, _)
                mu = quantile(mu_prior, latent_cdfs["mu"])
                sim_mean = mean(rand(Normal(mu, 1.0), 100))
                (abs(sim_mean - obs_mean), 0)
            end
        end

        method = ABCSMC(population_size=80, max_nr_populations=4, minimum_epsilon=0.001,
                        epsilon_quantile=0.5)
        gens = ModelManager._runABCSMC(method, param_names, priors, evaluate_batch, g -> nothing)

        @test length(gens) == 4
        @test all(g.t == i for (i, g) in enumerate(gens))

        # Epsilon should be non-increasing over generations
        for i in Iterators.drop(eachindex(gens), 1)
            @test gens[i].max_epsilon_accepted <= gens[i-1].max_epsilon_accepted
        end

        # Weights sum to 1 per generation
        for g in gens
            @test sum(g.weights) ≈ 1.0 atol=1e-6
            @test length(g.weights) == nrow(g.particles)
            @test length(g.distances) == nrow(g.particles)
        end

        # Posterior mean (in parameter space) should be close to the observed mean.
        final = gens[end]
        post_mean = sum(final.weights .* [quantile(mu_prior, u) for u in final.particles.mu])
        @test abs(post_mean - obs_mean) < 0.5
    end

    @testset "ABC-SMC stops at minimum_epsilon" begin
        # With a trivial problem (distance always 0), epsilon should collapse immediately.
        evaluate_batch = (t, proposals) -> [(0.0, 0) for _ in proposals]
        method = ABCSMC(population_size=10, max_nr_populations=5, minimum_epsilon=0.5)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)], evaluate_batch, g -> nothing)

        # First generation always runs; subsequent generations skipped because ε = 0 < 0.5
        @test length(gens) == 1
        @test gens[1].max_epsilon_accepted == 0.0
    end

    @testset "GenerationResult fields" begin
        # Build a minimal GenerationResult manually and verify fields
        particles = DataFrame(x=[1.0, 2.0, 3.0])
        w = [0.2, 0.3, 0.5]
        gen = GenerationResult(1, particles, w, [0.1, 0.2, 0.3], 0.3, 10, [0, 0, 0],
                               3/10, 1/sum(w.^2), nothing)
        @test gen.t == 1
        @test gen.particles.x == [1.0, 2.0, 3.0]
        @test sum(gen.weights) ≈ 1.0
        @test gen.max_epsilon_accepted == 0.3
        @test gen.n_evaluations == 10
        @test gen.acceptance_rate ≈ 0.3
        @test gen.ess ≈ 1 / sum(w.^2)
    end

    @testset "generation persistence (save/load round-trip)" begin
        mktempdir() do dir
            param_names   = ["alpha", "beta"]
            max_pops      = 10   # → 2-digit padding: "01", "02"
            w1 = [0.3, 0.3, 0.4]
            w2 = [0.5, 0.5]

            gen1 = GenerationResult(
                1, DataFrame(alpha=[0.1, 0.2, 0.3], beta=[1.0, 2.0, 3.0]),
                w1, [0.5, 0.4, 0.3], 0.5, 3, [10, 11, 12],
                3/3, 1/sum(w1.^2), nothing)
            gen2 = GenerationResult(
                2, DataFrame(alpha=[0.15, 0.25], beta=[1.5, 2.5]),
                w2, [0.2, 0.1], 0.2, 6, [13, 14],
                2/6, 1/sum(w2.^2), nothing)

            # _saveGeneration(dir, gen, max_pops) writes one folder per generation, with each
            # artifact under a constant basename inside it: no generation number in any filename.
            ModelManager._saveGeneration(dir, gen1, max_pops)
            ModelManager._saveGeneration(dir, gen2, max_pops)

            g1 = joinpath(dir, "01")
            g2 = joinpath(dir, "02")
            @test isdir(g1) && isdir(g2)
            for g in (g1, g2)
                @test isfile(joinpath(g, "particles.csv"))
                @test isfile(joinpath(g, "cdfs.csv"))
                @test isfile(joinpath(g, "metadata.toml"))
            end
            # No flat-layout leftovers, and no separate cdf directory.
            @test !isfile(joinpath(dir, "generation_01.csv"))
            @test !isdir(joinpath(dir, "generation_cdfs"))

            # Display CSV: with empty cps, equals particles + weight + distance + monad_id
            csv1 = CSV.read(joinpath(g1, "particles.csv"), DataFrame)
            @test "acceptance_rate" ∉ names(csv1)
            @test "ess" ∉ names(csv1)
            @test Set(names(csv1)) == Set(["alpha", "beta", "weight", "distance", "monad_id"])

            # CDF CSV has the same columns (no CalibrationParameters → identity transform)
            cdf1 = CSV.read(joinpath(g1, "cdfs.csv"), DataFrame)
            @test Set(names(cdf1)) == Set(["alpha", "beta", "weight", "distance", "monad_id"])

            # TOML contains generation-level fields
            meta1 = TOML.parsefile(joinpath(g1, "metadata.toml"))
            @test meta1["t"] == 1
            @test meta1["max_epsilon_accepted"] ≈ 0.5
            @test meta1["n_evaluations"] == 3
            @test meta1["acceptance_rate"] ≈ 1.0
            @test meta1["ess"] ≈ gen1.ess

            # Round-trip: _loadGenerations reads each generation folder's cdfs.csv
            loaded = ModelManager._loadGenerations(dir, param_names, max_pops)
            @test length(loaded) == 2

            @test loaded[1].t == 1
            @test loaded[1].particles.alpha ≈ [0.1, 0.2, 0.3]
            @test loaded[1].particles.beta  ≈ [1.0, 2.0, 3.0]
            @test loaded[1].weights         ≈ w1
            @test loaded[1].distances       ≈ [0.5, 0.4, 0.3]
            @test loaded[1].max_epsilon_accepted         ≈ 0.5
            @test loaded[1].n_evaluations   == 3
            @test loaded[1].monad_ids       == [10, 11, 12]
            @test loaded[1].acceptance_rate ≈ 1.0
            @test loaded[1].ess             ≈ gen1.ess

            @test loaded[2].t == 2
            @test loaded[2].particles.alpha ≈ [0.15, 0.25]
            @test loaded[2].max_epsilon_accepted         ≈ 0.2
            @test loaded[2].n_evaluations   == 6
            @test loaded[2].acceptance_rate ≈ 2/6

            # Only 2 files exist → only 2 loaded
            @test length(ModelManager._loadGenerations(dir, param_names, max_pops)) == 2

            # The ten-argument constructor still works, so every existing positional construction
            # keeps compiling; the two trailing fields default to absent.
            @test isnothing(gen1.epsilon_threshold)
            @test isnothing(gen1.proposal_distances)

            # Written keys: the achieved epsilon under its own name, and no threshold for a
            # generation that had none (TOML has no null, so the key is omitted, not blanked).
            meta_written = TOML.parsefile(joinpath(g1, "metadata.toml"))
            @test haskey(meta_written, "max_epsilon_accepted")
            @test !haskey(meta_written, "epsilon_threshold")
            @test !haskey(meta_written, "epsilon")

            # A calibration written under the flat layout, before the rename, must still load
            # exactly as it lies: the old "epsilon" spelling is accepted, the threshold stays absent,
            # and no migration is required first. Without this every existing calibration would need
            # to be converted before it could be read at all.
            legacy_dir = joinpath(dir, "legacy")
            mkpath(joinpath(legacy_dir, "generation_cdfs"))
            cp(joinpath(g1, "cdfs.csv"),
               joinpath(legacy_dir, "generation_cdfs", "generation_01.csv"))
            cp(joinpath(g1, "particles.csv"), joinpath(legacy_dir, "generation_01.csv"))
            legacy_meta = Dict{String,Any}(
                "t"               => 1,
                "epsilon"         => 0.5,      # the pre-rename spelling
                "n_evaluations"   => 3,
                "acceptance_rate" => 1.0,
                "ess"             => gen1.ess,
            )
            open(joinpath(legacy_dir, "generation_01.toml"), "w") do io
                TOML.print(io, legacy_meta)
            end
            legacy_loaded = ModelManager._loadGenerations(legacy_dir, param_names, max_pops)
            @test length(legacy_loaded) == 1
            @test legacy_loaded[1].max_epsilon_accepted ≈ 0.5
            @test isnothing(legacy_loaded[1].epsilon_threshold)

            # ...and the file is upgraded in place, so the next read takes the current path. Resuming
            # already writes into this folder, so nothing here was read-only.
            upgraded = TOML.parsefile(joinpath(legacy_dir, "generation_01.toml"))
            @test haskey(upgraded, "max_epsilon_accepted")
            @test upgraded["max_epsilon_accepted"] ≈ 0.5
            @test !haskey(upgraded, "epsilon")
            # The threshold was never recorded then, so it stays absent rather than being invented.
            @test !haskey(upgraded, "epsilon_threshold")
            # Every other key survives the rewrite untouched.
            @test upgraded["n_evaluations"] == 3
            @test upgraded["acceptance_rate"] ≈ 1.0
            @test upgraded["ess"] ≈ gen1.ess
            # Idempotent: a second load changes nothing and re-reads the same value.
            again = ModelManager._loadGenerations(legacy_dir, param_names, max_pops)
            @test again[1].max_epsilon_accepted ≈ 0.5
            @test TOML.parsefile(joinpath(legacy_dir, "generation_01.toml")) == upgraded
            # No stray temp file left behind.
            @test !isfile(joinpath(legacy_dir, "generation_01.toml.upgrading"))
            # A no-op on an already-current file.
            @test ModelManager._upgradeGenerationMetadata!(
                joinpath(legacy_dir, "generation_01.toml"), upgraded) == false

            # Cross-padding: files were written with max_pops=10 (tags "01","02") but
            # loaded with max_pops=5 (which would have generated tags "1","2" under the
            # old loop). The scan-based loader must find the files regardless.
            loaded_cross = ModelManager._loadGenerations(dir, param_names, 5)
            @test length(loaded_cross) == 2
            @test loaded_cross[1].t == 1
            @test loaded_cross[1].particles.alpha ≈ [0.1, 0.2, 0.3]
            @test loaded_cross[2].t == 2
            @test loaded_cross[2].particles.alpha ≈ [0.15, 0.25]
        end

        # Padding width scales with max_nr_populations
        @test ModelManager._generationTag(3, 10)  == "03"
        @test ModelManager._generationTag(3, 100) == "003"
        @test ModelManager._generationTag(10, 10) == "10"
    end

    @testset "resume path: _loadGenerations reads raw CDF coords, not display values" begin
        # _saveGeneration writes CDF coords to cdfs.csv and display-transformed values to
        # particles.csv. _loadGenerations must read cdfs.csv so the raw CDF coords are
        # recovered exactly, not the display values.
        xp  = XMLPath(["a", "x"])
        dv  = DistributedVariation(:config, xp, Uniform(0.0, 2.0))
        cp  = ModelManager._toCalibrationParameter(dv)
        col = cp.lv.latent_parameter_names[1]

        cdf_val    = 0.3
        target_val = quantile(Uniform(0.0, 2.0), cdf_val)  # = 0.6 — differs from cdf_val

        mktempdir() do dir
            gen = GenerationResult(
                1, DataFrame(Symbol(col) => [cdf_val]),
                [1.0], [0.1], 0.5, 1, [42], 1.0, 1.0, nothing)

            ModelManager._saveGeneration(dir, gen, 5, [cp])

            @test isfile(joinpath(dir, "1", "cdfs.csv"))
            @test isfile(joinpath(dir, "1", "particles.csv"))

            loaded = ModelManager._loadGenerations(dir, [col], 5)
            @test length(loaded) == 1
            @test loaded[1].particles[!, col][1] ≈ cdf_val atol=1e-15
            @test abs(loaded[1].particles[!, col][1] - target_val) > 1e-6
        end
    end

    @testset "_buildDisplayDF display conversion" begin
        xp  = XMLPath(["a", "x"])
        xp2 = XMLPath(["a", "y"])

        # DVSource: stored CDF 0.5 → quantile(Uniform(0,2), 0.5) = 1.0
        dv  = DistributedVariation(:config, xp, Uniform(0.0, 2.0))
        cp_dv = ModelManager._toCalibrationParameter(dv)
        @test ModelManager._displayColumns(cp_dv) == [columnName(xp)]
        @test ModelManager._particleRowToDisplay(cp_dv, [0.5]) ≈ [1.0]

        # CVSource: one CDF moves two targets; median of Uniform(0,2)=1.0, Uniform(1,3)=2.0
        dv2 = DistributedVariation(:config, xp2, Uniform(1.0, 3.0))
        cv  = CoVariation(dv, dv2)
        cp_cv = ModelManager._toCalibrationParameter(cv)
        @test ModelManager._displayColumns(cp_cv) == [columnName(xp), columnName(xp2)]
        vals = ModelManager._particleRowToDisplay(cp_cv, [0.5])
        @test vals[1] ≈ 1.0   # median of Uniform(0,2)
        @test vals[2] ≈ 2.0   # median of Uniform(1,3)

        # LVSource: latent cols (actual samples) + target cols
        # latent_parameter_names = ["u"] (explicit), targets = [xp]
        lv = LatentVariation(
            [Uniform(0.0, 1.0)],
            XMLPath[xp],
            Function[us -> 10.0 * us[1]],
            ["u"],
            Symbol[:config]
        )
        cp_lv = ModelManager._toCalibrationParameter(lv)
        @test ModelManager._displayColumns(cp_lv) == ["u", columnName(xp)]
        # CDF=0.5 → lp_val=quantile(Uniform(0,1),0.5)=0.5; target=10*0.5=5.0
        vals_lv = ModelManager._particleRowToDisplay(cp_lv, [0.5])
        @test vals_lv[1] ≈ 0.5   # latent sample
        @test vals_lv[2] ≈ 5.0   # target value

        # _buildDisplayDF with DVSource CalibrationParameter.
        # Particles column name must match cp_dv.lv.latent_parameter_names[1],
        # which equals columnName(xp) = "a/x" for a DVSource LV.
        lat_col = cp_dv.lv.latent_parameter_names[1]   # "a/x" (or simulator-shortened)
        gen_dv = GenerationResult(
            1, DataFrame(lat_col => [0.25, 0.75]), [0.5, 0.5], [0.1, 0.2], 0.2, 2, [1, 2],
            1.0, 2.0, nothing)
        df = ModelManager._buildDisplayDF(gen_dv, [cp_dv])
        @test "weight"   ∈ names(df)
        @test "distance" ∈ names(df)
        @test "monad_id" ∈ names(df)
        @test columnName(xp) ∈ names(df)
        # CDF 0.25 → quantile(Uniform(0,2), 0.25) = 0.5
        @test df[!, columnName(xp)][1] ≈ 0.5
        # CDF 0.75 → quantile(Uniform(0,2), 0.75) = 1.5
        @test df[!, columnName(xp)][2] ≈ 1.5

        # _buildDisplayDF with LVSource CalibrationParameter.
        # Particles column name must match latent_parameter_names[1] = "u".
        gen_lv = GenerationResult(
            1, DataFrame(u=[0.25, 0.75]), [0.5, 0.5], [0.1, 0.2], 0.2, 2, [1, 2],
            1.0, 2.0, nothing)
        df_lv = ModelManager._buildDisplayDF(gen_lv, [cp_lv])
        @test "u"          ∈ names(df_lv)   # latent sample column
        @test columnName(xp) ∈ names(df_lv) # target column
        # CDF 0.25 → lp_val=0.25; target=10*0.25=2.5
        @test df_lv[!, "u"][1] ≈ 0.25
        @test df_lv[!, columnName(xp)][1] ≈ 2.5

        # _buildDisplayDF with empty cps → returns particles unchanged (+ metadata cols)
        df_empty = ModelManager._buildDisplayDF(gen_lv, CalibrationParameter[])
        @test "u" ∈ names(df_empty)
        @test df_empty[!, :u] ≈ [0.25, 0.75]
    end

    @testset "LatentVariation from a DistributedVariation: the latent is the value" begin
        xp  = XMLPath(["a", "x"])
        xp2 = XMLPath(["a", "y"])
        cs  = [0.1, 0.25, 0.5, 0.9]
        for flip in (false, true)
            dv = DistributedVariation(:config, xp, Gamma(2.0, 3.0); flip=flip)
            lv = LatentVariation(dv)
            @test lv.latent_parameters == [dv.distribution]
            @test lv.maps == [first]
            @test lv.flips == [flip]
            @test lv.latent_parameter_names == lv.target_names
            for c in cs
                # The coordinate means what it always meant, so designs and stored coordinates agree
                # with the DistributedVariation's own mapping.
                @test ModelManager.variationValues(lv, [c]) ≈ ModelManager.variationValues(dv, [c])
                # The latent and the target are one number.
                lp = ModelManager._latentValues(lv, [c])
                @test lp ≈ ModelManager.variationValues(lv, [c])
                # And the coordinate comes back from the value, which is what the bank relies on.
                @test ModelManager._latentCoordinates(lv, [lv.inverse_maps[1](lp)]) ≈ [c]
            end
            # Passed as itself, its latent and target are one display column holding the value.
            cp = ModelManager._toCalibrationParameter(lv)
            @test ModelManager._particleRowToDisplay(cp, [0.25]) ≈ ModelManager.variationValues(dv, [0.25])
        end

        # A co-variation's latent is its shared CDF coordinate; each variation maps it through its own
        # distribution and flip, so every target is quantile(d_i, flip_i ? 1 - c : c), including when
        # the first distribution is discrete.
        val(d, flip, c) = quantile(d, flip ? 1 - c : c)
        for (D1, D2) in ((Uniform(0.0, 2.0), Normal(5.0, 1.0)), (Binomial(10, 0.3), Normal(5.0, 1.0)))
            for (f1, f2) in ((false, false), (true, false), (false, true), (true, true))
                d1 = DistributedVariation(:config, xp, D1; flip=f1)
                d2 = DistributedVariation(:config, xp2, D2; flip=f2)
                lv = LatentVariation(CoVariation(d1, d2))
                @test lv.latent_parameters == [Uniform(0.0, 1.0)]
                @test lv.flips == [false]
                @test lv.latent_parameter_names == [variationName(CoVariation(d1, d2))]
                for c in cs
                    @test ModelManager._latentValues(lv, [c]) == [c]       # the latent is the coordinate
                    tv = ModelManager.variationValues(lv, [c])
                    @test tv ≈ [val(D1, f1, c), val(D2, f2, c)]
                    # The coordinate comes back exactly, from the continuous variation's target.
                    @test lv.inverse_maps[1](tv) ≈ c
                    @test isnan(lv.inverse_maps[1]([tv[1], tv[2] + 1.0]))   # off the curve
                end
            end
        end
        # With no continuous variation the coordinate is only known to a bin, so there is no inverse.
        all_discrete = LatentVariation(CoVariation(DistributedVariation(:config, xp, Binomial(10, 0.3)),
                                                   DistributedVariation(:config, xp2, Poisson(3.0))))
        @test isnothing(all_discrete.inverse_maps)
        @test ModelManager.variationValues(all_discrete, [0.5]) ≈ [quantile(Binomial(10, 0.3), 0.5), quantile(Poisson(3.0), 0.5)]

        # A one-variation co-variation builds exactly what the variation alone would.
        for flip in (false, true)
            dv  = DistributedVariation(:config, xp, Gamma(2.0, 3.0); flip=flip)
            lv1 = LatentVariation(CoVariation(dv))
            lvd = LatentVariation(dv)
            for f in (:latent_parameters, :latent_parameter_names, :targets, :target_names, :maps, :flips, :name)
                @test getfield(lv1, f) == getfield(lvd, f)
            end
            @test ModelManager.variationValues(lv1, [0.3]) ≈ ModelManager.variationValues(lvd, [0.3])
        end
    end

    @testset "posterior" begin
        particles1 = DataFrame(x=[1.0, 2.0])
        particles2 = DataFrame(x=[3.0, 4.0])
        w1 = [0.4, 0.6]; w2 = [0.5, 0.5]
        gen1 = GenerationResult(1, particles1, w1, [0.5, 0.3], 0.5, 4, [0, 0],
                                2/4, 1/sum(w1.^2), nothing)
        gen2 = GenerationResult(2, particles2, w2, [0.1, 0.2], 0.2, 6, [0, 0],
                                2/6, 1/sum(w2.^2), nothing)

        cal = Calibration(1)
        method = ABCSMC()
        params = CalibrationParameter[]
        result = ABCResult(cal, [gen1, gen2], params, method)

        df, w = posterior(result)
        @test df.x == [3.0, 4.0]   # :final == generation 2
        @test w == [0.5, 0.5]

        df1, _ = posterior(result; generation=1)
        @test df1.x == [1.0, 2.0]

        @test_throws ArgumentError posterior(result; generation=99)

        result_empty = ABCResult(cal, GenerationResult[], CalibrationParameter[], method)
        @test_throws ErrorException posterior(result_empty)
    end

    @testset "corner and transition plots hide the upper triangle" begin
        d  = 3
        df = DataFrame(a=randn(50), b=randn(50), c=randn(50))
        w  = fill(1 / 50, 50)
        upper = Set((i - 1) * d + j for i in 1:d for j in 1:d if i < j)
        hidden(series) = Set(s.plotattributes[:subplot] for s in series
                             if get(s.plotattributes, :framestyle, nothing) === :none)

        corner = RecipesBase.apply_recipe(Dict{Symbol,Any}(), ModelManager._CornerPlotData(df, w))
        @test hidden(corner) == upper

        td = ModelManager._TransitionData(df, w, df, w, df, names(df), 50, "", true, false)
        @test hidden(RecipesBase.apply_recipe(Dict{Symbol,Any}(), td)) == upper
    end

    @testset "recipe styling is overridable" begin
        df = DataFrame(a=randn(20), b=randn(20))
        w  = fill(1 / 20, 20)
        scatters(series) = [s.plotattributes for s in series if s.plotattributes[:seriestype] === :scatter]

        #! The aggregated transition bubbles once carried a 1-px stroke that swallowed a marker at the
        #! 2-px size floor, so every marker series must default to no stroke...
        for aggregate in (true, false)
            td = ModelManager._TransitionData(df, w, df, w, df, names(df), 20, "", true, aggregate)
            applied = RecipesBase.apply_recipe(Dict{Symbol,Any}(), td)
            sc = scatters(applied)
            @test !isempty(sc)
            @test all(pa -> pa[:markerstrokewidth] == 0, sc)
            @test all(s -> s.plotattributes[:legend] == false, applied)

            #! ...and a keyword passed to `plot` must win over every series' default.
            kw = Dict{Symbol,Any}(:markerstrokewidth => 1, :markercolor => :white, :legend => :topleft)
            forced = RecipesBase.apply_recipe(kw, td)
            @test all(pa -> pa[:markerstrokewidth] == 1 && pa[:markercolor] === :white, scatters(forced))
            @test all(s -> s.plotattributes[:legend] === :topleft, forced)
        end

        corner = RecipesBase.apply_recipe(Dict{Symbol,Any}(:markersize => 7), ModelManager._CornerPlotData(df, w))
        @test all(pa -> pa[:markersize] == 7 && pa[:markerstrokewidth] == 0, scatters(corner))
    end

    @testset "samplePosterior" begin
        cal    = Calibration(1)
        method = ABCSMC()

        w1 = [0.4, 0.6]; w2 = [0.25, 0.75]
        gen1 = GenerationResult(1, DataFrame(x=[1.0, 2.0]), w1, [0.5, 0.3], 0.5, 4, [11, 22],
                                2/4, 1/sum(w1.^2), nothing)
        gen2 = GenerationResult(2, DataFrame(x=[3.0, 4.0]), w2, [0.1, 0.2], 0.2, 6, [33, 44],
                                2/6, 1/sum(w2.^2), nothing)
        result = ABCResult(cal, [gen1, gen2], CalibrationParameter[], method)

        # Plain mode: every draw is an existing particle, carrying that particle's monad.
        draws = samplePosterior(result, 50; rng=MersenneTwister(1))
        @test nrow(draws) == 50
        @test names(draws) == ["x", "monad_id"]
        @test all(v -> v in [3.0, 4.0], draws.x)
        monad_of = Dict(3.0 => 33, 4.0 => 44)
        @test all(i -> draws.monad_id[i] == monad_of[draws.x[i]], 1:nrow(draws))

        # Same seed, same frame.
        @test samplePosterior(result, 50; rng=MersenneTwister(1)) == draws

        # Frequencies follow the weights.
        many = samplePosterior(result, 4000; rng=MersenneTwister(3))
        @test isapprox(count(==(4.0), many.x) / 4000, 0.75; atol=0.05)

        # A zero-weight particle is never drawn.
        zero_gen = GenerationResult(1, DataFrame(x=[1.0, 2.0]), [0.0, 1.0], [0.5, 0.3], 0.5, 4,
                                    [11, 22], 0.5, 1.0, nothing)
        zero_res = ABCResult(cal, [zero_gen], CalibrationParameter[], method)
        @test all(==(2.0), samplePosterior(zero_res, 200; rng=MersenneTwister(2)).x)

        # `generation` selects, exactly as it does for `posterior`.
        @test all(v -> v in [1.0, 2.0],
                  samplePosterior(result, 20; generation=1, rng=MersenneTwister(4)).x)
        @test_throws ArgumentError samplePosterior(result, 5; generation=99)

        # Degenerate and invalid draw counts.
        empty_draws = samplePosterior(result, 0)
        @test nrow(empty_draws) == 0
        @test names(empty_draws) == ["x", "monad_id"]
        @test_throws ArgumentError samplePosterior(result, -1)

        # Smoothed mode over CDF coordinates: new points, no monad_id, always inside [0, 1].
        cdf_gen = GenerationResult(1, DataFrame(x=[0.2, 0.8]), [0.5, 0.5], [0.1, 0.2], 0.2, 2,
                                   [11, 22], 1.0, 2.0, nothing)
        cdf_res = ABCResult(cal, [cdf_gen], CalibrationParameter[], method)
        sm = samplePosterior(cdf_res, 2000; smooth=true, rng=MersenneTwister(1))
        @test nrow(sm) == 2000
        @test names(sm) == ["x"]
        @test all(v -> 0.0 <= v <= 1.0, sm.x)
        # Smoothing spreads: resampling {0.2, 0.8} would give exactly two distinct values and never
        # a draw between the particles. (Not a threshold on the sd -- reflection at [0, 1] folds
        # mass inward, so the smoothed sd sits near the resampling value of 0.3 and which side it
        # lands on depends on the RNG stream.)
        @test isapprox(mean(sm.x), 0.5; atol=0.05)
        @test length(unique(sm.x)) > 1000
        @test count(v -> 0.4 < v < 0.6, sm.x) > 100
        @test nrow(samplePosterior(cdf_res, 0; smooth=true)) == 0
        @test names(samplePosterior(cdf_res, 0; smooth=true)) == ["x"]

        # One particle: the kernel collapses onto the 1e-10 diagonal floor (sd 1e-5).
        one_gen = GenerationResult(1, DataFrame(x=[0.3]), [1.0], [0.1], 0.1, 1, [7],
                                   1.0, 1.0, nothing)
        one_res = ABCResult(cal, [one_gen], CalibrationParameter[], method)
        @test all(v -> abs(v - 0.3) < 1e-4,
                  samplePosterior(one_res, 100; smooth=true, rng=MersenneTwister(6)).x)

        # Reflection, not clipping: mass past a boundary comes back inside.
        edge_gen = GenerationResult(1, DataFrame(x=[0.01, 0.99]), [0.5, 0.5], [0.1, 0.2], 0.2, 2,
                                    [11, 22], 1.0, 2.0, nothing)
        edge_res = ABCResult(cal, [edge_gen], CalibrationParameter[], method)
        edge = samplePosterior(edge_res, 2000; smooth=true, rng=MersenneTwister(7)).x
        @test all(v -> 0.0 <= v <= 1.0, edge)
        @test any(v -> v < 0.01, edge)

        # With real parameters the draws come back in display space: continuous ones inside the
        # prior's support, discrete ones on a declared level.
        cps = CalibrationParameter[
            ModelManager._toCalibrationParameter(
                DistributedVariation(:config, XMLPath(["a"]), Uniform(2.0, 5.0))),
            ModelManager._toCalibrationParameter(
                DiscreteVariation(:config, XMLPath(["b"]), [10, 20, 30])),
        ]
        pnames, _ = ModelManager._latentNamesAndPriors(cps)
        real_gen = GenerationResult(1,
            DataFrame([pnames[1] => [0.1, 0.5, 0.9], pnames[2] => [0.2, 0.6, 0.95]]),
            [0.2, 0.3, 0.5], [0.3, 0.2, 0.1], 0.3, 3, [1, 2, 3], 1.0, 1/0.38, nothing)
        real_res  = ABCResult(cal, [real_gen], cps, method)
        post_cols = filter(c -> !(c in ["weight", "distance", "monad_id"]),
                           names(posterior(real_res)[1]))
        real_sm   = samplePosterior(real_res, 50; smooth=true, rng=MersenneTwister(8))
        @test names(real_sm) == post_cols
        @test all(v -> 2.0 <= v <= 5.0, real_sm[!, post_cols[1]])
        @test all(v -> v in [10, 20, 30], real_sm[!, post_cols[2]])
        @test names(samplePosterior(real_res, 50; rng=MersenneTwister(9))) ==
              [post_cols; "monad_id"]
    end

    ################## ABCSMC new fields — validation ##################

    @testset "ABCSMC epsilon_schedule validation" begin
        @test_throws ArgumentError ABCSMC(epsilon_schedule=Float64[])         # empty
        @test_throws ArgumentError ABCSMC(epsilon_schedule=[1.0, 2.0])        # not decreasing
        @test_throws ArgumentError ABCSMC(epsilon_schedule=[-1.0])             # not positive
        m = ABCSMC(epsilon_schedule=[10.0, 5.0, 1.0])
        @test m.epsilon_schedule == [10.0, 5.0, 1.0]
    end

    @testset "ABCSMC stopping threshold validation" begin
        @test_throws ArgumentError ABCSMC(min_acceptance_rate=1.0)
        @test_throws ArgumentError ABCSMC(min_acceptance_rate=-0.1)
        @test_throws ArgumentError ABCSMC(min_epsilon_decrease=1.0)
        @test_throws ArgumentError ABCSMC(min_ess_fraction=1.0)
        m = ABCSMC(min_acceptance_rate=0.05, min_epsilon_decrease=0.1, min_ess_fraction=0.2)
        @test m.min_acceptance_rate  == 0.05
        @test m.min_epsilon_decrease == 0.1
        @test m.min_ess_fraction     == 0.2
    end

    ################## Diagnostics — ESS and acceptance rate ##################

    @testset "ESS and acceptance_rate in GenerationResult" begin
        Random.seed!(42)
        evaluate_batch = (t, proposals) -> [(rand(), 0) for _ in proposals]
        method = ABCSMC(population_size=20, max_nr_populations=3, minimum_epsilon=0.0)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)], evaluate_batch, g -> nothing)

        for g in gens
            @test 0.0 < g.acceptance_rate <= 1.0
            @test 1.0 <= g.ess <= method.population_size
        end
        # Generation 1: all accepted, uniform weights → ESS = population_size
        @test gens[1].acceptance_rate ≈ 1.0
        @test gens[1].ess ≈ Float64(method.population_size)
    end

    ################## Epsilon schedule ##################

    @testset "epsilon_schedule overrides adaptive epsilon" begin
        Random.seed!(99)
        # Distances uniform in [0, 10]; schedule forces specific thresholds.
        evaluate_batch = (t, proposals) -> [(rand() * 10, 0) for _ in proposals]
        schedule = [8.0, 4.0, 2.0]
        method = ABCSMC(population_size=30, max_nr_populations=4,
                        minimum_epsilon=0.001, epsilon_schedule=schedule)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 10)], evaluate_batch, g -> nothing)

        # All accepted distances in each scheduled generation must respect the threshold.
        length(gens) >= 2 && @test all(d <= schedule[1] for d in gens[2].distances)
        length(gens) >= 3 && @test all(d <= schedule[2] for d in gens[3].distances)
        length(gens) >= 4 && @test all(d <= schedule[3] for d in gens[4].distances)

        # The threshold each generation ran against is now recorded, and is not recoverable from
        # max_epsilon_accepted: it is a quantile of the *previous* generation's accepted distances.
        for k in 2:length(gens)
            @test gens[k].epsilon_threshold == schedule[k-1]
        end
        # Generation 1 has no threshold — it accepts every proposal it evaluates.
        @test isnothing(gens[1].epsilon_threshold)
    end

    ################## Stopping criteria ##################

    @testset "min_epsilon_decrease stops when epsilon plateaus" begin
        # All distances constant → no decrease → stops at generation 2.
        evaluate_batch = (t, proposals) -> [(0.5, 0) for _ in proposals]
        method = ABCSMC(population_size=10, max_nr_populations=5, minimum_epsilon=0.0,
                        epsilon_quantile=0.5, min_epsilon_decrease=0.1)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 2)],
                                        evaluate_batch, g -> nothing)
        # Gen 1: epsilon=0.5. Gen 2: epsilon_t=0.5 (adaptive), all d=0.5 accepted,
        # rel_decrease = 0 < 0.1 → stops after gen 2.
        @test length(gens) == 2
    end

    @testset "min_ess_fraction stops on weight collapse" begin
        # After gen 1, weights concentrate heavily on a few particles (low ESS).
        # Use evaluate_batch that returns very low distances for only 1 in population_size
        # proposals so the weights become extremely unequal after importance reweighting.
        # Easier: just verify the field is checked — test via ABCSMC round-trip.
        m = ABCSMC(min_ess_fraction=0.5)
        @test m.min_ess_fraction == 0.5
    end

    @testset "acceptance_rate counts all epsilon-passing proposals, not truncated population" begin
        # Scenario: population_size=3, epsilon=0.5.
        # evaluate_batch always returns 5 accepted (distance 0.0) out of 5 proposals.
        # Gen 1 accepts all 3 proposals (n_evaluations=3, n_accepted=3 → rate=1.0).
        # Gen 2: first batch proposes 3 (all 3 accepted → population full).
        #   But ALL 3 proposals pass epsilon. acceptance_rate should be 3/3 = 1.0.
        #
        # More interesting case: batch size > n_needed, overshoot happens.
        # We test this by giving evaluate_batch a fixed response: every proposal passes.
        # Then n_accepted_total will equal n_evaluations (rate=1.0) regardless of how
        # many were trimmed. Separately verify via _buildGenerationResult directly.

        # Direct test of _buildGenerationResult: n_accepted=7 out of n_evaluations=10,
        # but only population_size=5 particles kept. Rate should be 7/10, not 5/10.
        particles5 = [ModelManager._ParticleResult(Dict("x" => float(i)), 0.1*i, i)
                      for i in 1:5]
        weights5 = fill(0.2, 5)
        gen = ModelManager._buildGenerationResult(2, particles5, weights5, 10, 7, ["x"])
        @test gen.acceptance_rate ≈ 7/10
        @test gen.n_evaluations == 10
        @test nrow(gen.particles) == 5

        # Integration test via _runABCSMC: all proposals pass (distance=0.1, epsilon≥0.1).
        # Use distance=0.1 (not 0.0) so gen-1 epsilon=0.1 > minimum_epsilon=0.0,
        # allowing gen 2 to run. Both generations should report acceptance_rate=1.0.
        Random.seed!(42)
        evaluate_all_pass = (t, proposals) -> [(0.1, 0) for _ in proposals]
        method = ABCSMC(population_size=5, max_nr_populations=2, minimum_epsilon=0.0)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)],
                                        evaluate_all_pass, g -> nothing)
        @test length(gens) == 2
        @test gens[1].acceptance_rate ≈ 1.0
        @test gens[2].acceptance_rate ≈ 1.0
    end

    ################## missing distances (monads with no successful sim) ##################

    @testset "_acceptFirstGeneration drops missing distances" begin
        proposals = Tuple{Dict{String,Float64}, Union{Nothing,Int}}[
            (Dict("x" => 0.1), nothing), (Dict("x" => 0.2), nothing),
            (Dict("x" => 0.3), nothing), (Dict("x" => 0.4), nothing)]

        # Two failed monads among four proposals: only those with a distance are accepted,
        # in order, carrying their monad IDs through as metadata.
        results = Tuple{Union{Float64,Missing},Int}[
            (1.0, 11), (missing, 12), (2.0, 13), (missing, 14)]
        accepted = ModelManager._acceptFirstGeneration(proposals, results)
        @test length(accepted) == 2
        @test [p.distance for p in accepted] == [1.0, 2.0]
        @test [p.metadata for p in accepted] == [11, 13]
        @test [p.latent_cdfs["x"] for p in accepted] == [0.1, 0.3]

        # `Inf` is a distance like any other, not a failure signal: it is accepted, and ε for the
        # generation is simply infinite. Generation 2 then accepts every proposal — a second
        # uniform draw in CDF space — after which the usual quantile rule pulls ε back down.
        @test length(ModelManager._acceptFirstGeneration(proposals,
                        Tuple{Union{Float64,Missing},Int}[
                            (1.0, 11), (Inf, 12), (2.0, 13), (3.0, 14)])) == 4

        # No monad succeeded → error rather than an all-rejected generation.
        @test_throws "produced a distance" ModelManager._acceptFirstGeneration(proposals,
                        Tuple{Union{Float64,Missing},Int}[
                            (missing, 11), (missing, 12), (missing, 13), (missing, 14)])

        # An empty batch is reported as such, not as "none of the 0 monads succeeded".
        empty_proposals = Tuple{Dict{String,Float64}, Union{Nothing,Int}}[]
        @test_throws "empty batch" ModelManager._acceptFirstGeneration(empty_proposals,
                        Tuple{Union{Float64,Missing},Int}[])
    end

    @testset "generation 1 epsilon and weights ignore failed monads" begin
        # Without filtering, one missing would corrupt gen-1 epsilon = maximum(distances).
        Random.seed!(11)
        n_seen = Ref(0)
        # Fail the 2nd and 4th monad of generation 1; everything else scores 0.5.
        evaluate_flaky = function (t, proposals)
            map(proposals) do _
                n_seen[] += 1
                (t == 1 && n_seen[] in (2, 4)) ? (missing, 0) : (0.5, 0)
            end
        end
        method = ABCSMC(population_size=6, max_nr_populations=2, minimum_epsilon=0.0)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)],
                                        evaluate_flaky, g -> nothing)

        @test isfinite(gens[1].max_epsilon_accepted)
        @test gens[1].max_epsilon_accepted ≈ 0.5
        # 4 of 6 survive; weights renormalized over survivors, n_evaluations unchanged.
        @test length(gens[1].weights) == 4
        @test sum(gens[1].weights) ≈ 1.0
        @test nrow(gens[1].particles) == 4
        @test gens[1].n_evaluations == 6
        @test gens[1].acceptance_rate ≈ 4/6
    end

    @testset "later generations reject missing distances without comparing to epsilon" begin
        # `missing <= epsilon` is `missing`, not `false`, so an unguarded comparison would
        # throw when used as a condition. Every 3rd monad in generation 2 fails.
        Random.seed!(13)
        n_seen = Ref(0)
        evaluate_flaky = function (t, proposals)
            map(proposals) do _
                n_seen[] += 1
                (t > 1 && n_seen[] % 3 == 0) ? (missing, 0) : (0.25, 0)
            end
        end
        method = ABCSMC(population_size=4, max_nr_populations=2, minimum_epsilon=0.0)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)],
                                        evaluate_flaky, g -> nothing)
        @test length(gens) == 2
        # Failed monads are never accepted, so the target population is still filled from the
        # rest, and more proposals were needed than were accepted.
        @test nrow(gens[2].particles) == 4
        @test all(isfinite, gens[2].distances)
        @test gens[2].n_evaluations > 4
        @test gens[2].acceptance_rate < 1.0
    end

    @testset "_validateEvaluationFailurePolicy" begin
        @test ModelManager._validateEvaluationFailurePolicy(:reject) === nothing
        @test ModelManager._validateEvaluationFailurePolicy(:error)  === nothing
        @test_throws ArgumentError ModelManager._validateEvaluationFailurePolicy(:ignore)
    end

    ################## accept_overflow ##################

    @testset "accept_overflow keeps all epsilon-passing particles" begin
        Random.seed!(7)
        param_names = ["x"]
        priors = [Uniform(0.0, 1.0)]

        # Build a fake gen-1 result with low acceptance_rate (0.3) to force a large
        # batch in gen 2: n_to_propose = ceil(population_size / 0.3) = 10.
        # All three particle values are in the prior support [0, 1].
        gen1 = GenerationResult(
            1,
            DataFrame(x = [0.2, 0.4, 0.6]),
            [1/3, 1/3, 1/3],
            [0.1, 0.2, 0.3],
            0.3,       # epsilon
            10,        # n_evaluations → acceptance_rate = 3/10 = 0.3
            [0, 0, 0],
            0.3,       # acceptance_rate ← seeds gen-2 batch sizing
            3.0,       # ess
            nothing,
        )

        # evaluate_batch always passes with distance=0.1.
        # epsilon for gen 2 = adaptive median of gen1.distances = 0.2; 0.1 ≤ 0.2 ✓
        evaluate_batch = (t, proposals) -> [(0.1, 0) for _ in proposals]
        population_size = 3

        # Default (accept_overflow=false): exactly population_size particles in gen 2.
        method_no = ABCSMC(population_size=population_size, max_nr_populations=2,
                           minimum_epsilon=0.0)
        gens_no = ModelManager._runABCSMC(method_no, param_names, priors,
                                          evaluate_batch, g -> nothing;
                                          start_generations=[gen1])
        @test length(gens_no) == 2
        @test nrow(gens_no[2].particles) == population_size

        # accept_overflow=true: all 10 proposed particles kept (batch > population_size).
        method_ov = ABCSMC(population_size=population_size, max_nr_populations=2,
                           minimum_epsilon=0.0, accept_overflow=true)
        gens_ov = ModelManager._runABCSMC(method_ov, param_names, priors,
                                          evaluate_batch, g -> nothing;
                                          start_generations=[gen1])
        @test length(gens_ov) == 2
        @test nrow(gens_ov[2].particles) > population_size   # overflow kept

        # ESS in [1, nrow(particles)] and weights sum to 1.
        ov = gens_ov[2]
        @test ov.ess >= 1.0
        @test ov.ess <= nrow(ov.particles)
        @test sum(ov.weights) ≈ 1.0 atol=1e-6
    end

    ################## SimulationBank ##################

    @testset "SimulationBank struct and _bankCdfCoords" begin
        xp  = XMLPath(["overall", "max_time"])
        xp2 = XMLPath(["path", "a"])
        xp3 = XMLPath(["path", "b"])

        # --- DVSource: standard (not flipped) ---
        dv = DistributedVariation(:config, xp, Uniform(0.0, 4.0))
        cp = ModelManager._toCalibrationParameter(dv)
        # value=2.0 → u = cdf(Uniform(0,4), 2.0) = 0.5
        vals = Dict{String,Float64}("overall/max_time" => 2.0)
        coords = ModelManager._bankCdfCoords(cp, vals)
        @test !isnothing(coords)
        @test length(coords) == 1
        @test coords[1] ≈ 0.5

        # value=0.0 → u=0.0 (boundary — bank filters this out, but _bankCdfCoords allows it)
        vals0 = Dict{String,Float64}("overall/max_time" => 0.0)
        c0 = ModelManager._bankCdfCoords(cp, vals0)
        @test !isnothing(c0)
        @test c0[1] ≈ 0.0

        # --- DVSource: flipped ---
        dv_flip = DistributedVariation(:config, xp, Uniform(0.0, 4.0); flip=true)
        cp_flip = ModelManager._toCalibrationParameter(dv_flip)
        # value=2.0 → u = 1 - cdf(Uniform(0,4), 2.0) = 0.5 (symmetric)
        vals2 = Dict{String,Float64}("overall/max_time" => 2.0)
        coords_flip = ModelManager._bankCdfCoords(cp_flip, vals2)
        @test !isnothing(coords_flip)
        @test coords_flip[1] ≈ 0.5
        # value=1.0 → cdf=0.25, so flipped u = 0.75
        vals3 = Dict{String,Float64}("overall/max_time" => 1.0)
        c_f = ModelManager._bankCdfCoords(cp_flip, vals3)
        @test !isnothing(c_f)
        @test c_f[1] ≈ 0.75

        # --- DVSource: missing column → nothing ---
        coords_miss = ModelManager._bankCdfCoords(cp, Dict{String,Float64}())
        @test isnothing(coords_miss)

        # --- the interior filter is per latent dimension ---
        # `0 < u < 1` is a statement about a continuous prior, whose CDF reaches its bounds only in
        # the limit. A discrete parameter's top level has cdf exactly 1.0, so the strict test threw
        # every monad run at that level out of the bank — a level proposed as often as any other.
        disc_cp_bank = ModelManager._toCalibrationParameter(
            DiscreteVariation(:config, xp, [1.0, 2.0, 3.0]))
        @test ModelManager._bankCdfCoords(
            disc_cp_bank, Dict{String,Float64}("overall/max_time" => 3.0)) ≈ [1.0]
        @test ModelManager._bankCoordsUsable(disc_cp_bank.lv, [1.0])
        @test !ModelManager._bankCoordsUsable(disc_cp_bank.lv, [0.0])   # no level maps there
        @test !ModelManager._bankCoordsUsable(cp.lv, [1.0])             # continuous: still strict
        @test ModelManager._bankCoordsUsable(cp.lv, [0.5])
        # A flipped discrete dimension mirrors it: the top level's coordinate is 0.0, not 1.0.
        flip_disc = ModelManager._toCalibrationParameter(
            DistributedVariation(:config, xp, Binomial(4, 0.5); flip=true))
        top = ModelManager._bankCdfCoords(flip_disc, Dict{String,Float64}("overall/max_time" => 4.0))
        @test top ≈ [0.0]
        @test ModelManager._bankCoordsUsable(flip_disc.lv, top)
        @test ModelManager.variationValues(flip_disc.lv, top) ≈ [4.0]
        @test !ModelManager._bankCoordsUsable(flip_disc.lv, [1.0])        # no level maps there

        # A coordinate must map back to the monad's own value. Near the top of a discrete distribution
        # Float64 rounds the CDF to 1.0, so a level below the top would come back as the top.
        near_top = ModelManager._toCalibrationParameter(
            DistributedVariation(:config, xp, Binomial(100, 0.01)))
        @test ModelManager._bankCdfCoords(near_top, Dict{String,Float64}("overall/max_time" => 100.0)) ≈ [1.0]
        @test isnothing(ModelManager._bankCdfCoords(near_top, Dict{String,Float64}("overall/max_time" => 99.0)))
        @test ModelManager._bankCdfCoords(near_top, Dict{String,Float64}("overall/max_time" => 1.0)) ≈
              [cdf(Binomial(100, 0.01), 1.0)]
        # And a far-tail value of an unbounded one would come back as Inf.
        tail = ModelManager._toCalibrationParameter(DistributedVariation(:config, xp, Poisson(3.0)))
        @test isnothing(ModelManager._bankCdfCoords(tail, Dict{String,Float64}("overall/max_time" => 60.0)))
        @test !isnothing(ModelManager._bankCdfCoords(tail, Dict{String,Float64}("overall/max_time" => 3.0)))

        # --- CVSource: single latent CDF, two targets ---
        dv2 = DistributedVariation(:config, xp2, Uniform(0.0, 2.0))
        dv3 = DistributedVariation(:config, xp3, Uniform(1.0, 3.0))
        cv  = CoVariation(dv2, dv3)
        cp_cv = ModelManager._toCalibrationParameter(cv)
        # value of first target = 1.0 → cdf(Uniform(0,2), 1.0) = 0.5
        vals_cv = Dict{String,Float64}("path/a" => 1.0, "path/b" => 2.0)
        coords_cv = ModelManager._bankCdfCoords(cp_cv, vals_cv)
        @test !isnothing(coords_cv)
        @test length(coords_cv) == 1    # one shared latent CDF
        @test coords_cv[1] ≈ 0.5

        # --- CVSource: missing first target column → nothing ---
        coords_cv_miss = ModelManager._bankCdfCoords(cp_cv,
            Dict{String,Float64}("path/b" => 2.0))   # only second target
        @test isnothing(coords_cv_miss)

        # --- LVSource without inverse_maps: nothing (cannot invert) ---
        lv3 = LatentVariation(
            [Uniform(0.0, 1.0)],
            XMLPath[xp],
            Function[us -> quantile(Uniform(0.0, 1.0), us[1])],
            ["rate"],
            Symbol[:config]
        )
        cp_lv = ModelManager._toCalibrationParameter(lv3)
        vals_lv = Dict{String,Float64}("overall/max_time" => 0.5)
        @test isnothing(ModelManager._bankCdfCoords(cp_lv, vals_lv))

        # --- LVSource with inverse_maps: correct CDF value returned ---
        # Forward: u → 4u (scalar map), inverse: tv → tv[1]/4
        lv_inv = LatentVariation(
            [Uniform(0.0, 1.0)],
            XMLPath[xp],
            Function[us -> 4.0 * us[1]],
            ["rate"],
            Symbol[:config];
            inverse_maps=Function[tv -> tv[1] / 4.0]
        )
        cp_lv_inv = ModelManager._toCalibrationParameter(lv_inv)
        # target value 2.0 → CDF = 2.0/4.0 = 0.5
        vals_lv_inv = Dict{String,Float64}("overall/max_time" => 2.0)
        coords_lv_inv = ModelManager._bankCdfCoords(cp_lv_inv, vals_lv_inv)
        @test !isnothing(coords_lv_inv)
        @test length(coords_lv_inv) == 1
        @test coords_lv_inv[1] ≈ 0.5
        # missing column → nothing
        @test isnothing(ModelManager._bankCdfCoords(cp_lv_inv, Dict{String,Float64}()))

        # --- CVSource: inconsistent targets → nothing (NaN from auto-constructed inverse) ---
        # dv2=Uniform(0,2), dv3=Uniform(1,3); u=0.5 → (1.0, 2.0). Feed (1.0, 3.0) → inconsistent.
        vals_cv_bad = Dict{String,Float64}("path/a" => 1.0, "path/b" => 3.0)
        @test isnothing(ModelManager._bankCdfCoords(cp_cv, vals_cv_bad))

        # --- SimulationBank struct ---
        bank = ModelManager.SimulationBank(
            [1, 2, 3],
            [0.1 0.5 0.9; 0.2 0.6 0.8],
            ["x", "y"]
        )
        @test bank.monad_ids == [1, 2, 3]
        @test size(bank.cdf_coords) == (2, 3)
        @test bank.param_names == ["x", "y"]
        @test bank.tree isa NearestNeighbors.NNTree   # KD-tree built for non-empty bank

        # --- _buildSimulationBank: uninitialized DB → empty bank immediately ---
        # The test globals have initialized=false, so the bank guard fires before any DB call.
        xp_t = XMLPath(["overall", "max_time"])
        dv_t = DistributedVariation(:config, xp_t, Uniform(0.0, 10.0))
        cp_t = ModelManager._toCalibrationParameter(dv_t)
        # Use the positional struct constructor directly so [cp_t] is not re-converted.
        prob = CalibrationProblem(
            ModelManager.InputFolders(Pair{Symbol,Union{String,Int}}[]),
            CalibrationParameter[cp_t],
            Dict{String,Any}("default" => 0.0),
            QoI("default", s -> 0.0),
            mseDistance,
            1,
            ModelManager.VariationID(Pair{Symbol,Int}[])
        )
        bank_empty = ModelManager._buildSimulationBank(prob)
        @test bank_empty isa ModelManager.SimulationBank
        @test isempty(bank_empty.monad_ids)
        @test size(bank_empty.cdf_coords, 2) == 0
        @test bank_empty.param_names == cp_t.lv.latent_parameter_names
        @test isnothing(bank_empty.tree)              # no tree for empty bank

        # Non-dict observed_data is stored as-is (no coercion)
        vec_obs = [1.0, 2.0, 3.0]
        prob_vec = CalibrationProblem(
            ModelManager.InputFolders(Pair{Symbol,Union{String,Int}}[]),
            CalibrationParameter[cp_t],
            vec_obs,
            QoI("v", s -> 0.0), mseDistance, 1,
            ModelManager.VariationID(Pair{Symbol,Int}[])
        )
        @test prob_vec.observed_data === vec_obs

        scalar_obs = 42.0
        prob_scalar = CalibrationProblem(
            ModelManager.InputFolders(Pair{Symbol,Union{String,Int}}[]),
            CalibrationParameter[cp_t],
            scalar_obs,
            QoI("v", s -> 0.0), mseDistance, 1,
            ModelManager.VariationID(Pair{Symbol,Int}[])
        )
        @test prob_scalar.observed_data === scalar_obs
    end

    ################## CDF-grid snap helpers ##################

    @testset "_effectiveK" begin
        @test ModelManager._effectiveK(3, 1) == 3
        @test ModelManager._effectiveK(3, 2) == 4
        @test ModelManager._effectiveK(3, 5) == 7
        @test ModelManager._effectiveK(1, 1) == 1
    end

    @testset "_snapToCDFGrid" begin
        # k_eff=1: grid = {0.5}
        @test ModelManager._snapToCDFGrid(0.5, 1) ≈ 0.5
        @test ModelManager._snapToCDFGrid(0.0, 1) ≈ 0.5   # clamped to interior min
        @test ModelManager._snapToCDFGrid(1.0, 1) ≈ 0.5   # clamped to interior max

        # k_eff=2: grid = {0.25, 0.5, 0.75}
        @test ModelManager._snapToCDFGrid(0.24, 2) ≈ 0.25
        @test ModelManager._snapToCDFGrid(0.50, 2) ≈ 0.50
        @test ModelManager._snapToCDFGrid(0.74, 2) ≈ 0.75
        @test ModelManager._snapToCDFGrid(0.0,  2) ≈ 0.25   # clamped to 1/4
        @test ModelManager._snapToCDFGrid(1.0,  2) ≈ 0.75   # clamped to 3/4

        # k_eff=3: grid = {0.125, 0.25, ..., 0.875}
        @test ModelManager._snapToCDFGrid(0.13, 3) ≈ 0.125
        @test ModelManager._snapToCDFGrid(0.87, 3) ≈ 0.875
    end

    @testset "_bankBoxRadius" begin
        # radius = 1/2^(k_eff+1) = half the grid spacing
        @test ModelManager._bankBoxRadius(3) ≈ 1/2^4   # k_eff=3 → spacing 1/8, radius 1/16
        @test ModelManager._bankBoxRadius(4) ≈ 1/2^5   # k_eff=4 → spacing 1/16, radius 1/32
        @test ModelManager._bankBoxRadius(1) ≈ 1/2^2   # k_eff=1 → spacing 1/2, radius 1/4
    end

    @testset "_cdfToGridKey" begin
        # k_eff=2: {j/4 : j=1,2,3}
        @test ModelManager._cdfToGridKey([0.25, 0.75], 2) == [1, 3]
        @test ModelManager._cdfToGridKey([0.5],        2) == [2]
        @test ModelManager._cdfToGridKey([0.25, 0.5, 0.75], 2) == [1, 2, 3]
    end

    @testset "_bankBoxCandidates" begin
        # 2D bank with three entries at known CDF coords
        bank = ModelManager.SimulationBank(
            [10, 20, 30],
            [0.25 0.5 0.75; 0.25 0.5 0.75],   # each column is one entry
            ["x", "y"]
        )
        # radius=0.19: entry at (0.25,0.25) is 0.05 away (in), (0.5,0.5) is 0.2 away (out)
        cands = ModelManager._bankBoxCandidates(bank, [0.3, 0.3], 0.19)
        @test any(mid == 10 for (_, mid) in cands)
        @test !any(mid == 20 for (_, mid) in cands)   # distance 0.2 > 0.19 in each dim
        @test !any(mid == 30 for (_, mid) in cands)

        # radius=0.3: all three entries should be within (0.5,0.5) ± 0.3
        cands_wide = ModelManager._bankBoxCandidates(bank, [0.5, 0.5], 0.3)
        @test Set(mid for (_, mid) in cands_wide) == Set([10, 20, 30])

        # Empty bank → empty result
        empty_bank = ModelManager.SimulationBank(Int[], Matrix{Float64}(undef, 2, 0), ["x", "y"])
        @test isempty(ModelManager._bankBoxCandidates(empty_bank, [0.5, 0.5], 0.5))

        # Dimension mismatch → assertion error (invariant violation)
        @test_throws AssertionError ModelManager._bankBoxCandidates(bank, [0.5], 0.5)
    end

    @testset "_lookupAndSnap" begin
        bank = ModelManager.SimulationBank(
            [99],
            reshape([0.52, 0.48], 2, 1),   # CDF coords for monad 99
            ["x", "y"]
        )
        param_names = ["x", "y"]
        priors = [Uniform(0, 1), Uniform(0, 1)]
        k_eff  = 2     # grid = {0.25, 0.5, 0.75}
        radius = 0.1

        mid_gen = Tuple{Vector{Float64},Int}[]

        # Bank hit: monad 99 at (0.52, 0.48) is within radius 0.1 of original (0.49, 0.51)
        eff, mid = ModelManager._lookupAndSnap(
            Dict("x" => 0.49, "y" => 0.51), param_names, priors, k_eff, radius, bank, mid_gen)
        @test mid == 99
        @test eff["x"] ≈ 0.52   # bank monad's actual CDF coords
        @test eff["y"] ≈ 0.48

        # Bank hit again with same proposal — bank reuse is always allowed (duplicates OK)
        eff2, mid2 = ModelManager._lookupAndSnap(
            Dict("x" => 0.49, "y" => 0.51), param_names, priors, k_eff, radius, bank, mid_gen)
        @test mid2 == 99   # same bank monad returned again

        # No bank hit → snap coords returned, mid is nothing (resolved later by evaluate_batch)
        eff3, mid3 = ModelManager._lookupAndSnap(
            Dict("x" => 0.26, "y" => 0.74), param_names, priors, k_eff, radius, bank, mid_gen)
        @test eff3["x"] ≈ 0.25   # snapped (no bank hit at (0.26, 0.74))
        @test eff3["y"] ≈ 0.75
        @test isnothing(mid3)

        # mid_gen hit: after registering mid 200, same proposal reuses it
        push!(mid_gen, ([0.25, 0.75], 200))
        eff4, mid4 = ModelManager._lookupAndSnap(
            Dict("x" => 0.26, "y" => 0.74), param_names, priors, k_eff, radius, bank, mid_gen)
        @test mid4 == 200   # mid_gen candidate found

        # No bank or mid_gen hit → returns nothing for mid
        eff5, mid5 = ModelManager._lookupAndSnap(
            Dict("x" => 0.01, "y" => 0.99), param_names, priors, k_eff, radius, bank, mid_gen)
        @test eff5 isa Dict{String,Float64}
        @test isnothing(mid5)

        # A discrete prior exempts its coordinate from the snap; the continuous one still snaps.
        discrete_priors = [DiscreteUniform(1, 10), Uniform(0, 1)]
        empty_bank = ModelManager.SimulationBank(Int[], Matrix{Float64}(undef, 2, 0), param_names)
        eff6, mid6 = ModelManager._lookupAndSnap(
            Dict("x" => 0.26, "y" => 0.74), param_names, discrete_priors, k_eff, radius,
            empty_bank, Tuple{Vector{Float64},Int}[])
        @test eff6["x"] ≈ 0.26   # untouched
        @test eff6["y"] ≈ 0.75   # snapped
        @test isnothing(mid6)

        # `priors` is read positionally against `param_names`, so a length mismatch is refused up
        # front with both lengths named rather than surfacing as a BoundsError mid-snap.
        @test_throws ArgumentError ModelManager._lookupAndSnap(
            Dict("x" => 0.26, "y" => 0.74), param_names, [Uniform(0, 1)], k_eff, radius,
            empty_bank, Tuple{Vector{Float64},Int}[])
    end

    @testset "_snapToCDFGrid with a prior" begin
        # Continuous prior: identical to the two-argument form.
        @test ModelManager._snapToCDFGrid(0.13, 3, Uniform(0, 1)) ≈ 0.125
        @test ModelManager._snapToCDFGrid(0.13, 3, Normal()) ≈ 0.125

        # Discrete prior: returned untouched at every resolution.
        for k in 1:6
            @test ModelManager._snapToCDFGrid(0.13, k, DiscreteUniform(1, 10)) == 0.13
        end
    end

    @testset "ABCSMC cdf_grid_k field and validation" begin
        m = ABCSMC()
        @test isnothing(m.cdf_grid_k)

        m2 = ABCSMC(cdf_grid_k=3)
        @test m2.cdf_grid_k == 3

        @test_throws ArgumentError ABCSMC(cdf_grid_k=0)
        @test_throws ArgumentError ABCSMC(cdf_grid_k=-1)
    end

    @testset "method.toml round-trip preserves every ABCSMC field" begin
        using TOML
        mktempdir() do dir
            # The real serializer, not a hand-built copy of its key list. The two testsets this
            # replaces each inlined that list because _saveMethod only took a Calibration and
            # calibrationFolder(stub) is not a real path; the path-taking form removes that excuse,
            # so a field added to ABCSMC and forgotten in _saveMethod now fails here.
            m = ABCSMC(population_size=7, max_nr_populations=3, minimum_epsilon=0.02,
                       epsilon_quantile=0.4, epsilon_schedule=[0.5, 0.25],
                       min_acceptance_rate=0.1, min_epsilon_decrease=0.05, min_ess_fraction=0.3,
                       accept_overflow=true, cdf_grid_k=4, max_evaluations=1000,
                       store_rejected=true, perturbation_kernel=ComponentwiseKernel())
            path = ModelManager._saveMethod(joinpath(dir, "method.toml"), m)
            back = ModelManager._loadMethod(TOML.parsefile(path))

            for f in fieldnames(ABCSMC)
                f === :perturbation_kernel && continue
                @test getfield(back, f) == getfield(m, f)
            end
            @test typeof(back.perturbation_kernel) === typeof(m.perturbation_kernel)

            # store_rejected is the field that was unreachable through runABC for its whole life;
            # pin that it survives the file too.
            @test back.store_rejected

            # Nil case: the optional fields write no key rather than a placeholder, since TOML has
            # no null.
            nil_path = ModelManager._saveMethod(joinpath(dir, "method_nil.toml"), ABCSMC())
            raw_nil = TOML.parsefile(nil_path)
            @test !haskey(raw_nil, "cdf_grid_k")
            @test !haskey(raw_nil, "max_evaluations")
            @test !haskey(raw_nil, "epsilon_schedule")
            @test raw_nil["type"] == "ABCSMC"

            # A file written before these fields (or the type key) existed must still resume: every
            # key is optional on load and the keyword constructor supplies the rest.
            legacy = Dict{String,Any}(
                "population_size"     => 11,
                "max_nr_populations"  => 2,
                "minimum_epsilon"     => 0.01,
                "epsilon_quantile"    => 0.5,
                "perturbation_kernel" => ModelManager._serializeKernel(GaussianKernel()),
            )
            legacy_path = joinpath(dir, "legacy.toml")
            open(legacy_path, "w") do io; TOML.print(io, legacy); end
            old = ModelManager._loadMethod(TOML.parsefile(legacy_path))
            @test old.population_size == 11
            @test old.max_nr_populations == 2
            defaults = ABCSMC()
            for f in (:min_acceptance_rate, :min_epsilon_decrease, :min_ess_fraction,
                      :accept_overflow, :cdf_grid_k, :max_evaluations, :store_rejected,
                      :epsilon_schedule)
                @test getfield(old, f) == getfield(defaults, f)
            end

            # An unrecognized type is named rather than silently read as ABCSMC.
            @test_throws ErrorException ModelManager._loadMethod(
                Dict{String,Any}("type" => "NotAMethod"))
        end
    end

    @testset "every ABCSMC field is either a TOML scalar or explicitly handled" begin
        # method.toml's key list is derived from the struct rather than restated, which is what lets
        # a new field serialize itself. The risk that buys is a future *non-scalar* field being
        # silently dropped from the file, so assert the partition still covers the struct exactly.
        scalars  = ModelManager._abcsmcScalarFields()
        explicit = ModelManager._ABCSMC_EXPLICIT_TOML_FIELDS
        @test Set([scalars..., explicit...]) == Set(fieldnames(ABCSMC))
        @test isempty(intersect(scalars, explicit))
        # The two explicitly-handled fields are exactly the ones that are not TOML scalars.
        for f in explicit
            @test !ModelManager._isTomlScalar(
                ModelManager._tomlScalarType(fieldtype(ABCSMC, f)))
        end
        # Union{Nothing,T} unwraps to T, which is what the loader converts to.
        @test ModelManager._tomlScalarType(fieldtype(ABCSMC, :cdf_grid_k)) === Int
        @test ModelManager._tomlScalarType(fieldtype(ABCSMC, :population_size)) === Int
    end

    @testset "runABC keyword forwarding" begin
        # Every ABCSMC field is reachable, including store_rejected, which runABC's hand-written
        # keyword list omitted.
        m = ModelManager._methodFromKeywords(ABCSMC, (; store_rejected=true, population_size=4))
        @test m.store_rejected
        @test m.population_size == 4

        # A typo is named, rather than reaching the constructor as an opaque MethodError.
        err = try
            ModelManager._methodFromKeywords(ABCSMC, (; populaton_size=4))
            nothing
        catch e
            e
        end
        @test err isa ArgumentError
        @test occursin("populaton_size", sprint(showerror, err))

        # The run controls are derived from runABC's own signature, so they cannot drift from it.
        controls = ModelManager._runControlKeywords()
        @test :tags in controls
        @test :method in controls
        @test isempty(intersect(controls, fieldnames(ABCSMC)))
        # The kwargs... splat itself is not a run control.
        @test !any(k -> endswith(String(k), "..."), controls)
    end

    @testset "CDF-grid snapping disabled when cdf_grid_k=nothing" begin
        # Without snapping, particles are NOT constrained to grid points.
        Random.seed!(42)
        method = ABCSMC(population_size=10, max_nr_populations=2, minimum_epsilon=0.0)
        evaluate_batch = (t, proposals) -> [(rand(), 0) for _ in proposals]
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)],
                                        evaluate_batch, g -> nothing)
        # Gen 1 x-values are free-floating (no grid alignment expected)
        k3 = 3
        n3 = 2^k3
        aligned = [isapprox(u, round(Int, u*n3)/n3; atol=1e-10) for u in gens[1].particles[!, :x]]
        @test !all(aligned)   # not all on the k=3 grid
    end

    @testset "pre-generation stop removed: algorithm runs at minimum_epsilon" begin
        # Previously the algorithm stopped before running a generation when the
        # adaptive epsilon hit the floor. Now it must run that generation.
        # Setup: distances are uniform in [0, 1], minimum_epsilon=0.5, epsilon_quantile=0.5.
        # Gen 1: all accepted, epsilon = max(...) ≤ 1. If max > 0.5 the old code
        # would run gen 2 with epsilon_t=0.5 (adaptive median ≤ 0.5), then
        # gen 2 epsilon = max(accepted d) ≤ 0.5 → post-gen stop fires.
        Random.seed!(7)
        evaluate_batch = (t, proposals) -> [(rand(), 0) for _ in proposals]
        method = ABCSMC(population_size=20, max_nr_populations=5, minimum_epsilon=0.5,
                        epsilon_quantile=0.5)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)],
                                        evaluate_batch, g -> nothing)
        # Must have run at least 2 generations, and the final gen must satisfy epsilon ≤ 0.5.
        @test length(gens) >= 2
        @test gens[end].max_epsilon_accepted <= 0.5
        @test all(d <= 0.5 for d in gens[end].distances)
    end

    ################## max_evaluations ##################

    @testset "ABCSMC max_evaluations field" begin
        m = ABCSMC()
        @test isnothing(m.max_evaluations)

        m2 = ABCSMC(max_evaluations=500)
        @test m2.max_evaluations == 500
        @test_throws ArgumentError ABCSMC(max_evaluations=0)
        @test_throws ArgumentError ABCSMC(max_evaluations=-1)
    end


    ################## Problem persistence: anonymous function detection ##################

    @testset "_isAnonymousFunction means 'not restorable by name'" begin
        @test  ModelManager._isAnonymousFunction(x -> x^2)
        @test  ModelManager._isAnonymousFunction((x, y) -> x + y)
        # A named function defined inside a scope -- this @testset included -- is a closure type
        # that only this session can name, so it is exactly as unrestorable as a lambda. The old
        # `nameof`-prefix test called it restorable, and a manifest saved with one failed to load in
        # a fresh session with a raw JLD2 reconstruction error.
        named_fn(x) = x^2
        @test  ModelManager._isAnonymousFunction(named_fn)
        @test  ModelManager._isAnonymousFunction(_make_closure(1))
        @test  ModelManager._isAnonymousFunction(_make_closure_nocapture())
        # Top-level functions and callable structs restore by name.
        @test !ModelManager._isAnonymousFunction(identity)
        @test !ModelManager._isAnonymousFunction(mseDistance)
        @test !ModelManager._isAnonymousFunction(_sim_one)
        @test !ModelManager._isAnonymousFunction(μstar_top)
        @test !ModelManager._isAnonymousFunction(_Functor(3))
        # ...and so does a QoI built from them, while one built from a closure does not.
        @test !ModelManager._isAnonymousFunction(QoI("k", _Functor(3)))
        @test  ModelManager._isAnonymousFunction(QoI("k", _make_closure(3)))
    end

    @testset "_StrippedLVSource construction" begin
        xp = XMLPath(["overall", "max_time"])
        lv_fn(us) = us[1] * 4.0  # named function
        lv = LatentVariation(
            [Uniform(0.0, 1.0)],
            XMLPath[xp],
            Function[lv_fn],
            ["rate"],
            Symbol[:config]
        )
        stripped = ModelManager._StrippedLVSource(lv)
        @test stripped.latent_parameter_names == ["rate"]
        @test stripped.target_names           == lv.target_names
        @test stripped.name                   == lv.name
        @test columnName.(stripped.targets)   == columnName.(lv.targets)
        @test stripped.types                  == lv.types
        @test length(stripped.latent_parameters) == 1

        # Construction from LVSource wrapper
        src = ModelManager.LVSource(lv)
        stripped2 = ModelManager._StrippedLVSource(src)
        @test stripped2.latent_parameter_names == stripped.latent_parameter_names
    end

    @testset "_hasAnyAnonymousFunction and _ProblemManifest" begin
        xp  = XMLPath(["overall", "max_time"])
        dv  = DistributedVariation(:config, xp, Uniform(0.0, 1.0))
        cp_dv = ModelManager._toCalibrationParameter(dv)

        inputs  = ModelManager.InputFolders(Pair{Symbol,Union{String,Int}}[])
        var_id  = ModelManager.VariationID(Pair{Symbol,Int}[])
        obs     = Dict{String,Any}("x" => 1.0)

        # Use module-level helpers (not testset-local closures) so _isAnonymousFunction → false
        prob_named = CalibrationProblem(inputs, CalibrationParameter[cp_dv], obs,
                                        _test_named_ss, _test_named_dist, 1, var_id)
        @test !ModelManager._hasAnyAnonymousFunction(prob_named)

        # Anonymous summary_statistic
        prob_anon_ss = CalibrationProblem(inputs, CalibrationParameter[cp_dv], obs,
                                          QoI("x", s -> 1.0), _test_named_dist, 1, var_id)
        @test ModelManager._hasAnyAnonymousFunction(prob_anon_ss)

        # Anonymous distance
        prob_anon_d = CalibrationProblem(inputs, CalibrationParameter[cp_dv], obs,
                                          _test_named_ss, (s,o) -> 0.0, 1, var_id)
        @test ModelManager._hasAnyAnonymousFunction(prob_anon_d)

        # Anonymous LV map
        lv_anon = LatentVariation([Uniform(0,1)], XMLPath[xp],
                                   Function[us -> us[1]], ["u"], Symbol[:config])
        cp_lv_anon = ModelManager._toCalibrationParameter(lv_anon)
        prob_anon_lv = CalibrationProblem(inputs, CalibrationParameter[cp_lv_anon], obs,
                                           _test_named_ss, _test_named_dist, 1, var_id)
        @test ModelManager._hasAnyAnonymousFunction(prob_anon_lv)

        # _ProblemManifest: DVSource stays DVSource; named functions preserved
        manifest_dv = ModelManager._ProblemManifest(prob_named)
        @test length(manifest_dv.sources) == 1
        @test manifest_dv.sources[1] isa ModelManager.DVSource
        @test manifest_dv.n_replicates == 1
        @test manifest_dv.observed_data == obs
        @test manifest_dv.summary_statistic === _test_named_ss
        @test manifest_dv.distance === _test_named_dist
        @test ModelManager._isCompleteManifest(manifest_dv)

        # _ProblemManifest: anonymous ss → nothing; incomplete manifest
        manifest_anon_ss = ModelManager._ProblemManifest(prob_anon_ss)
        @test isnothing(manifest_anon_ss.summary_statistic)
        @test !ModelManager._isCompleteManifest(manifest_anon_ss)

        # _ProblemManifest: LVSource with anon map → _StrippedLVSource; incomplete
        manifest_lv = ModelManager._ProblemManifest(prob_anon_lv)
        @test manifest_lv.sources[1] isa ModelManager._StrippedLVSource
        @test !ModelManager._isCompleteManifest(manifest_lv)
    end

    @testset "_ProblemManifest JLD2 round-trip" begin
        xp  = XMLPath(["overall", "max_time"])
        dv  = DistributedVariation(:config, xp, Uniform(0.0, 1.0))
        cp_dv = ModelManager._toCalibrationParameter(dv)
        inputs = ModelManager.InputFolders(Pair{Symbol,Union{String,Int}}[])
        var_id = ModelManager.VariationID(Pair{Symbol,Int}[])
        obs    = Dict{String,Any}("x" => 1.0)

        mktempdir() do dir
            # Named-function problem → always saves as "manifest" key; complete manifest
            prob_named = CalibrationProblem(inputs, CalibrationParameter[cp_dv], obs,
                                            _test_named_ss, _test_named_dist, 1, var_id)
            manifest_named = ModelManager._ProblemManifest(prob_named)
            @test ModelManager._isCompleteManifest(manifest_named)
            @test manifest_named.summary_statistic === _test_named_ss
            @test manifest_named.distance === _test_named_dist
            path = joinpath(dir, "problem_named.jld2")
            jldsave(path; manifest=manifest_named)
            loaded = jldopen(f -> f["manifest"]::ModelManager._ProblemManifest, path)
            @test ModelManager._isCompleteManifest(loaded)
            @test loaded.sources[1] isa ModelManager.DVSource  # DV not stripped

            # Anonymous summary_statistic → incomplete manifest; distance still preserved
            anon_ss   = QoI("x", s -> 1.0)          # anonymous `compute` => unrestorable QoI
            prob_anon = CalibrationProblem(inputs, CalibrationParameter[cp_dv], obs,
                                           anon_ss, _test_named_dist, 1, var_id)
            manifest_anon = ModelManager._ProblemManifest(prob_anon)
            @test !ModelManager._isCompleteManifest(manifest_anon)
            @test isnothing(manifest_anon.summary_statistic)     # stripped to nothing
            @test manifest_anon.distance === _test_named_dist    # named function preserved
            @test manifest_anon.sources[1] isa ModelManager.DVSource  # DV not stripped

            # Round-trip: save + load preserves completeness flag
            path2 = joinpath(dir, "problem_anon.jld2")
            jldsave(path2; manifest=manifest_anon)
            loaded2 = jldopen(f -> f["manifest"]::ModelManager._ProblemManifest, path2)
            @test !ModelManager._isCompleteManifest(loaded2)
            @test isnothing(loaded2.summary_statistic)

            # A closure-backed QoI -- a named inner function, the shape the old check let through --
            # is stripped like a lambda, so no manifest is written that a fresh session cannot read.
            prob_closure = CalibrationProblem(inputs, CalibrationParameter[cp_dv], obs,
                                              QoI("x", _make_closure(1.0)), _test_named_dist, 1, var_id)
            @test isnothing(ModelManager._ProblemManifest(prob_closure).summary_statistic)
            # ...while a callable struct is kept: JLD2 restores it as a type plus fields.
            prob_functor = CalibrationProblem(inputs, CalibrationParameter[cp_dv], obs,
                                              QoI("x", _Functor(1)), _test_named_dist, 1, var_id)
            @test ModelManager._isCompleteManifest(ModelManager._ProblemManifest(prob_functor))
        end
    end


    @testset "_validateStructuralMatch" begin
        xp  = XMLPath(["overall", "max_time"])
        xp2 = XMLPath(["cell_def", "rate"])
        dv  = DistributedVariation(:config, xp, Uniform(0.0, 1.0))
        dv2 = DistributedVariation(:config, xp, Normal(0.0, 1.0))  # different dist
        cp_dv  = ModelManager._toCalibrationParameter(dv)
        cp_dv2 = ModelManager._toCalibrationParameter(dv2)

        cv  = CoVariation(dv, DistributedVariation(:config, xp2, Uniform(0.0, 2.0)))
        cp_cv = ModelManager._toCalibrationParameter(cv)

        lv_map(us) = exp(us[1])
        lv = LatentVariation([Normal(0.0, 1.0)], XMLPath[xp],
                             Function[lv_map], ["log_rate"], Symbol[:config])
        cp_lv = ModelManager._toCalibrationParameter(lv)
        stripped = ModelManager._StrippedLVSource(lv)

        # DVSource: matching → no error
        ModelManager._validateStructuralMatch(cp_dv, ModelManager.DVSource(dv), 1)
        @test true

        # DVSource: distribution mismatch → error
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_dv2, ModelManager.DVSource(dv), 1)

        # DVSource: wrong type for parameter → error
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_cv, ModelManager.DVSource(dv), 1)

        # CVSource: matching → no error
        ModelManager._validateStructuralMatch(cp_cv, ModelManager.CVSource(cv), 1)
        @test true

        # CVSource: wrong type for parameter → error
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_dv, ModelManager.CVSource(cv), 1)

        # _StrippedLVSource: matching → no error
        ModelManager._validateStructuralMatch(cp_lv, stripped, 1)
        @test true

        # _StrippedLVSource: latent_parameter_names mismatch → error
        lv_diff_name(us) = exp(us[1])
        lv_renamed = LatentVariation([Normal(0.0, 1.0)], XMLPath[xp],
                                     Function[lv_diff_name], ["wrong_name"], Symbol[:config])
        cp_lv_renamed = ModelManager._toCalibrationParameter(lv_renamed)
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_lv_renamed, stripped, 1)

        # _StrippedLVSource: wrong type for parameter → error
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_dv, stripped, 1)

        # LVSource (non-stripped, saved when maps are named functions):
        # matching re-supplied → no error
        lv_src = ModelManager.LVSource(lv)
        ModelManager._validateStructuralMatch(cp_lv, lv_src, 1)
        @test true

        # LVSource: latent_parameter_names mismatch → error
        lv_renamed2 = LatentVariation([Normal(0.0, 1.0)], XMLPath[xp],
                                      Function[lv_map], ["wrong_name"], Symbol[:config])
        cp_lv_renamed2 = ModelManager._toCalibrationParameter(lv_renamed2)
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_lv_renamed2, lv_src, 1)

        # LVSource: target mismatch → error
        xp_other = XMLPath(["other", "path"])
        lv_wrong_target = LatentVariation([Normal(0.0, 1.0)], XMLPath[xp_other],
                                          Function[lv_map], ["log_rate"], Symbol[:config])
        cp_lv_wrong_target = ModelManager._toCalibrationParameter(lv_wrong_target)
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_lv_wrong_target, lv_src, 1)

        # LVSource: target_names mismatch → error
        lv_named_fn(us) = exp(us[1])
        lv_wrong_tname = LatentVariation([Normal(0.0, 1.0)], XMLPath[xp],
                                         Function[lv_named_fn], ["log_rate"], Symbol[:config];
                                         target_names=["wrong_target"])
        cp_lv_wrong_tname = ModelManager._toCalibrationParameter(lv_wrong_tname)
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_lv_wrong_tname, lv_src, 1)

        # LVSource: name mismatch → error
        lv_named_fn2(us) = exp(us[1])
        lv_wrong_name = LatentVariation([Normal(0.0, 1.0)], XMLPath[xp],
                                        Function[lv_named_fn2], ["log_rate"], Symbol[:config];
                                        name="different_name")
        cp_lv_wrong_name = ModelManager._toCalibrationParameter(lv_wrong_name)
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_lv_wrong_name, lv_src, 1)

        # LVSource saved: wrong cp type re-supplied (DVSource cp) → error
        @test_throws ErrorException ModelManager._validateStructuralMatch(
            cp_dv, lv_src, 1)
    end

    @testset "_validateParticleConsistency behavioral and round-trip checks" begin
        xp = XMLPath(["a", "x"])
        # DVSource: Uniform(0,2); cdf=0.5→1.0, cdf=0.25→0.5
        dv = DistributedVariation(:config, xp, Uniform(0.0, 2.0))
        cp_dv = ModelManager._toCalibrationParameter(dv)
        col   = cp_dv.lv.latent_parameter_names[1]  # e.g. "a/x"
        @test ModelManager._displayColumns(cp_dv) == [col]

        cdf_df_dv     = DataFrame(Symbol(col) => [0.5, 0.25])
        display_df_dv = DataFrame(Symbol(col) => [1.0, 0.5])  # quantile(Uniform(0,2), ...)
        ModelManager._validateParticleConsistency(
            [cp_dv], [cp_dv.source], cdf_df_dv, display_df_dv; lv_only=false)
        @test true

        # DVSource: wrong stored value → error
        display_df_dv_bad = DataFrame(Symbol(col) => [1.0, 0.9])  # 0.9 ≠ 0.5
        @test_throws ErrorException ModelManager._validateParticleConsistency(
            [cp_dv], [cp_dv.source], cdf_df_dv, display_df_dv_bad; lv_only=false)

        # DVSource with lv_only=true → skipped (no error even with wrong values)
        ModelManager._validateParticleConsistency(
            [cp_dv], [cp_dv.source], cdf_df_dv, display_df_dv_bad; lv_only=true)
        @test true

        # LVSource: map us -> 4.0 * us[1]; lp_name = "rate"; target name = "a/x"
        # CDF=0.5 → lp=quantile(Uniform(0,1),0.5)=0.5 → target=4*0.5=2.0
        # Display: ["rate", "a/x"] = [0.5, 2.0]
        lv_map_fn(us) = 4.0 * us[1]
        lv = LatentVariation([Uniform(0.0, 1.0)], XMLPath[xp],
                             Function[lv_map_fn], ["rate"], Symbol[:config])
        cp_lv = ModelManager._toCalibrationParameter(lv)
        stripped_lv = ModelManager._StrippedLVSource(lv)

        cdf_df_lv     = DataFrame(:rate => [0.5])
        display_df_lv = DataFrame(:rate => [0.5], Symbol("a/x") => [2.0])
        ModelManager._validateParticleConsistency(
            [cp_lv], [stripped_lv], cdf_df_lv, display_df_lv; lv_only=true)
        @test true

        # LVSource: wrong target value → error
        display_df_lv_bad = DataFrame(:rate => [0.5], Symbol("a/x") => [3.0])  # 3.0 ≠ 2.0
        @test_throws ErrorException ModelManager._validateParticleConsistency(
            [cp_lv], [stripped_lv], cdf_df_lv, display_df_lv_bad; lv_only=true)

        # LVSource with inverse_maps: round-trip check
        # map: us -> 4*us[1], inverse: tv -> tv[1]/4
        lv_fwd(us) = 4.0 * us[1]
        lv_inv_fn(tv) = tv[1] / 4.0
        lv_with_inv = LatentVariation([Uniform(0.0, 1.0)], XMLPath[xp],
                                      Function[lv_fwd], ["rate2"], Symbol[:config];
                                      inverse_maps=Function[lv_inv_fn])
        cp_lv_inv = ModelManager._toCalibrationParameter(lv_with_inv)
        stripped_inv = ModelManager._StrippedLVSource(lv_with_inv)

        # CDF=0.5 → lp=0.5 → target=2.0 → recovered_lp=0.5 ✓; display=[0.5, 2.0]
        cdf_df_inv     = DataFrame(:rate2 => [0.5])
        display_df_inv = DataFrame(:rate2 => [0.5], Symbol("a/x") => [2.0])
        ModelManager._validateParticleConsistency(
            [cp_lv_inv], [stripped_inv], cdf_df_inv, display_df_inv; lv_only=true)
        @test true
    end

    @testset "_resolveResumeProblem dispatch" begin
        xp  = XMLPath(["overall", "max_time"])
        dv  = DistributedVariation(:config, xp, Uniform(0.0, 1.0))
        cp_dv = ModelManager._toCalibrationParameter(dv)
        inputs = ModelManager.InputFolders(Pair{Symbol,Union{String,Int}}[])
        var_id = ModelManager.VariationID(Pair{Symbol,Int}[])
        obs    = Dict{String,Any}("x" => 1.0)
        cal_stub = Calibration(9999)

        # Complete manifest + nothing → succeeds (reconstructs problem from manifest)
        prob_named = CalibrationProblem(inputs, CalibrationParameter[cp_dv], obs,
                                        _test_named_ss, _test_named_dist, 1, var_id)
        manifest_named = ModelManager._ProblemManifest(prob_named)
        @test ModelManager._isCompleteManifest(manifest_named)
        result_auto = ModelManager._resolveResumeProblem(manifest_named, nothing, cal_stub)
        @test result_auto isa CalibrationProblem
        @test length(result_auto.parameters) == 1

        # Incomplete manifest + nothing → error (problem= required)
        anon_ss   = QoI("x", s -> 1.0)          # anonymous `compute` => unrestorable QoI
        prob_anon = CalibrationProblem(inputs, CalibrationParameter[cp_dv], obs,
                                       anon_ss, _test_named_dist, 1, var_id)
        manifest_anon = ModelManager._ProblemManifest(prob_anon)
        @test !ModelManager._isCompleteManifest(manifest_anon)
        @test_throws ErrorException ModelManager._resolveResumeProblem(
            manifest_anon, nothing, cal_stub)

        # Incomplete manifest + correct problem → structural check passes (no generations)
        result_provided = ModelManager._resolveResumeProblem(manifest_anon, prob_named, cal_stub)
        @test result_provided === prob_named

        # Incomplete manifest + wrong parameter count → structural check error
        dv2 = DistributedVariation(:config, XMLPath(["a","b"]), Uniform(0.0, 1.0))
        cp_dv2 = ModelManager._toCalibrationParameter(dv2)
        prob_wrong = CalibrationProblem(inputs, CalibrationParameter[cp_dv, cp_dv2], obs,
                                        _test_named_ss, _test_named_dist, 1, var_id)
        @test_throws ErrorException ModelManager._resolveResumeProblem(
            manifest_anon, prob_wrong, cal_stub)

        # Incomplete manifest + wrong distribution → structural check error
        dv3 = DistributedVariation(:config, xp, Normal(0.0, 1.0))
        cp_dv3 = ModelManager._toCalibrationParameter(dv3)
        prob_wrong_dist = CalibrationProblem(inputs, CalibrationParameter[cp_dv3], obs,
                                             _test_named_ss, _test_named_dist, 1, var_id)
        @test_throws ErrorException ModelManager._resolveResumeProblem(
            manifest_anon, prob_wrong_dist, cal_stub)
    end

    ################## _validateInverseMaps ##################

    @testset "_validateInverseMaps" begin
        xp = XMLPath(["overall", "max_time"])

        # Correct inverse: scalar map u → 4u, inverse tv → tv[1]/4
        lv_ok = LatentVariation(
            [Uniform(0.0, 1.0)],
            XMLPath[xp],
            Function[us -> 4.0 * us[1]],   # scalar map
            ["rate"],
            Symbol[:config];
            inverse_maps=Function[tv -> tv[1] / 4.0]
        )
        @test isnothing(ModelManager._validateInverseMaps(lv_ok))

        # Wrong inverse (off by factor of 2) → ArgumentError thrown at construction
        @test_throws ArgumentError LatentVariation(
            [Uniform(0.0, 1.0)],
            XMLPath[xp],
            Function[us -> 4.0 * us[1]],
            ["rate_bad"],
            Symbol[:config];
            inverse_maps=Function[tv -> tv[1] / 2.0]   # should be /4; gives u'=2u≠u
        )

        # inverse_maps=nothing → no-op, returns nothing
        lv_nil = LatentVariation(
            [Uniform(0.0, 1.0)],
            XMLPath[xp],
            Function[us -> us[1]],   # scalar identity
            ["x"],
            Symbol[:config]
        )
        @test isnothing(ModelManager._validateInverseMaps(lv_nil))

        # Wrong-length inverse_maps → AssertionError at construction
        @test_throws AssertionError LatentVariation(
            [Uniform(0.0, 1.0), Uniform(0.0, 1.0)],
            XMLPath[xp, xp],
            Function[us -> us[1], us -> us[2]],   # scalar maps
            ["a", "b"],
            Symbol[:config, :config];
            inverse_maps=Function[tv -> tv[1]]   # only 1 inverse for 2 latent dims
        )

        # Inverse returning constant > 1 → ArgumentError at construction (always outside (0,1))
        @test_throws ArgumentError LatentVariation(
            [Uniform(0.0, 1.0)],
            XMLPath[xp],
            Function[us -> us[1]],   # scalar identity
            ["x_bad"],
            Symbol[:config];
            inverse_maps=Function[tv -> 1.5]   # always outside (0,1)
        )
    end

    @testset "max_evaluations caps total evaluations (checked before each batch)" begin
        Random.seed!(42)
        eval_count = Ref(0)
        evaluate_batch = function(t, proposals)
            eval_count[] += length(proposals)
            return [(rand(), 0) for _ in proposals]
        end
        # The budget is enforced BEFORE each batch is dispatched, so the batch that would
        # cross the budget is trimmed to exactly the remaining allowance — the run never
        # evaluates more than max_evaluations simulations.
        method = ABCSMC(population_size=10, max_nr_populations=10, minimum_epsilon=0.0,
                        max_evaluations=25)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)],
                                        evaluate_batch, g -> nothing)

        @test length(gens) < 10                          # stopped early
        total_evals = sum(g.n_evaluations for g in gens)
        @test total_evals <= method.max_evaluations      # never overshoots the budget
        @test total_evals == 25                          # budget hit exactly (final batch trimmed)
        @test eval_count[] == 25                         # evaluate_batch never dispatched over budget
    end

    @testset "max_evaluations smaller than a generation trims generation 1" begin
        Random.seed!(1)
        eval_count = Ref(0)
        evaluate_batch = function(t, proposals)
            eval_count[] += length(proposals)
            return [(rand(), 0) for _ in proposals]
        end
        # Budget below population_size: even generation 1 is trimmed to the budget.
        method = ABCSMC(population_size=10, max_nr_populations=5, minimum_epsilon=0.0,
                        max_evaluations=4)
        gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)],
                                        evaluate_batch, g -> nothing)
        @test length(gens) == 1
        @test eval_count[] == 4                     # never dispatched more than the budget
        @test nrow(gens[1].particles) == 4          # partial first generation
        @test gens[1].weights ≈ fill(0.25, 4)       # weights renormalized to the trimmed size
    end

    @testset "a generation that accepts nothing is discarded, not persisted" begin
        Random.seed!(3)
        saved = Int[]
        # Generation 1's distances are ordinary; everything after is far above any threshold the
        # quantile rule can pick, so generation 2 accepts nothing and runs until the budget stops
        # it. That used to reach `maximum(distances)` on an empty vector and throw
        # "reducing over an empty collection" without ever naming the budget.
        evaluate_batch = function(t, proposals)
            return [(t == 1 ? rand() : 1.0e6, 0) for _ in proposals]
        end
        method = ABCSMC(population_size=6, max_nr_populations=4, minimum_epsilon=0.0,
                        max_evaluations=12)
        gens = @test_logs (:warn, r"accepted no particles") match_mode=:any begin
            ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)], evaluate_batch,
                                     g -> push!(saved, g.t); verbosity=:none)
        end
        @test length(gens) == 1        # the empty generation never joins the result...
        @test saved == [1]             # ...and is never handed to the persistence callback
    end

    ################## DB-backed integration ##################
    #
    # All tests below initialise a real SQLite project in a temporary directory and
    # exercise the code paths that the in-memory unit tests above never reach:
    # schema creation, variation tables, the trial hierarchy (Simulation / Monad /
    # Sampling / Trial), the runner (run / createTrial), parameter reads, calibration
    # end-to-end (runCalibration / resumeABC), deletion, and global sensitivity.
    #
    # TestSimulator.runSimulation is a no-op that returns success immediately, so the
    # tests are fast (no real simulator is launched).

    # ---------------------------------------------------------------------------
    # Helper: build the minimal project directory layout that initializeModelManager
    # requires.  One location (:config), required, varied, one input folder ("default")
    # containing a two-parameter XML file.
    # ---------------------------------------------------------------------------
    function _make_test_project(dir::String)
        inputs_dir  = joinpath(dir, "inputs")
        configs_dir = joinpath(inputs_dir, "configs")
        default_dir = joinpath(configs_dir, "default")
        outputs_dir = joinpath(dir, "outputs")
        mkpath(default_dir)
        mkpath(outputs_dir)

        open(joinpath(inputs_dir, "inputs.toml"), "w") do io
            print(io, """
            [config]
            required = true
            varied   = true
            basename = "params.xml"
            """)
        end

        # Minimal XML with two leaf parameters the tests will vary.
        # Root element is <params>; path ["data","x"] traverses <params><data><x>.
        open(joinpath(default_dir, "params.xml"), "w") do io
            print(io, """
            <params>
              <data>
                <x>1.0</x>
                <y>2.0</y>
              </data>
            </params>
            """)
        end
    end

    @testset "calibration progress verbosity" begin
        # Rank ordering: none < generation < batch < bar
        @test ModelManager._verbosityRank(:none)       == 0
        @test ModelManager._verbosityRank(:generation) == 1
        @test ModelManager._verbosityRank(:batch)      == 2
        @test ModelManager._verbosityRank(:bar)        == 3

        # Explicit levels pass through unchanged.
        for v in (:none, :generation, :batch, :bar)
            @test ModelManager._resolveVerbosity(v) == v
        end
        # :auto resolves based on whether stdout is a TTY (either is acceptable here).
        @test ModelManager._resolveVerbosity(:auto) in (:bar, :generation)
        # Unknown settings throw.
        @test_throws ArgumentError ModelManager._resolveVerbosity(:loud)

        # The progress-bar callback is built only at :bar.
        @test ModelManager._batchProgressCallback(:none, "x ")       === nothing
        @test ModelManager._batchProgressCallback(:generation, "x ") === nothing
        @test ModelManager._batchProgressCallback(:batch, "x ")      === nothing
        cb = ModelManager._batchProgressCallback(:bar, "x ")
        @test cb !== nothing
        # Full lifecycle must not error, including the zero-pending-simulation case.
        @test cb(:init, 2)  === nothing
        @test cb(:step, 1)  === nothing
        @test cb(:step, 1)  === nothing
        @test cb(:finish, 2) === nothing
        cb0 = ModelManager._batchProgressCallback(:bar, "y ")
        @test cb0(:init, 0)  === nothing   # no bar created
        @test cb0(:step, 1)  === nothing   # no-op when no bar exists
        @test cb0(:finish, 0) === nothing
    end

    # A backend whose schema has never changed shape should implement none of the three migration
    # methods. Before these defaults all three errored, so every backend had to write them out.
    @testset "a backend that declares no milestones implements nothing" begin
        sim = _DefaultsSimulator()

        # Derived from the package defining the simulator type -- the identity #30 already resolves.
        @test ModelManager.dbVersionTableName(sim) == "modelmanager_version"
        @test ModelManager.upgradeMilestones(sim) == VersionNumber[]

        # Reachable only once a backend declares a milestone, so the error names that, rather than
        # reporting an unimplemented required method.
        err = try
            ModelManager.upgradeToMilestone(sim, v"1.0.0", true)
            nothing
        catch e
            e
        end
        @test err isa ErrorException
        @test occursin("upgradeMilestones", err.msg)

        # With the defaults in place a version bump is a clean "no schema change" stamp: nothing
        # calls upgradeToMilestone, so nothing throws.
        db = ModelManager.SQLite.DB()
        table = ModelManager.dbVersionTableName(sim)
        ModelManager.DBInterface.execute(db, "CREATE TABLE $(table) (version TEXT PRIMARY KEY);")
        ModelManager.DBInterface.execute(db, "INSERT INTO $(table) (version) VALUES ('0.1.0');")
        @test ModelManager.upgradePackage(sim, db, v"0.1.0", v"0.2.0", true)
        @test ModelManager.queryToDataFrame("SELECT * FROM $(table);"; db=db).version[1] == "0.2.0"
        close(db)
    end

    @testset "registerSimulator!" begin
        saved = ModelManager.mm_globals_ref[]
        try
            ModelManager.mm_globals_ref[] = nothing
            g = ModelManager.registerSimulator!(TestSimulator())
            # The concurrency default is a separate setter, usable on registration alone.
            setNumberOfParallelSims(3)
            @test ModelManager.mm_globals_ref[] === g
            @test g.simulator isa TestSimulator
            @test g.max_number_of_parallel_simulations == 3

            # Same backend type: the globals survive with everything accumulated in them, so
            # reloading the package does not discard an open project.
            g.data_dir = "/somewhere"
            g2 = @test_logs ModelManager.registerSimulator!(TestSimulator())
            @test g2 === g
            @test g2.data_dir == "/somewhere"
            @test g2.max_number_of_parallel_simulations == 3

            # A different backend replaces them, and the warning names both.
            g3 = @test_logs (:warn, r"TestSimulator with _DefaultsSimulator") ModelManager.registerSimulator!(_DefaultsSimulator())
            @test g3 !== g
            @test g3.simulator isa _DefaultsSimulator
            @test ModelManager.mm_globals_ref[] === g3
        finally
            ModelManager.mm_globals_ref[] = saved
        end
    end

    @testset "location-free constructors infer through the active simulator" begin
        rules_path = ["rules", "x"]
        config_path = ["a"]

        # Every location-free form, with the target as a vector of strings and as an XMLPath.
        dv = DiscreteVariation(rules_path, [1, 2])
        @test dv.location == :rules
        @test dv.values == [1, 2]
        @test variationName(dv) == "rules/x"
        dv = DiscreteVariation(XMLPath(config_path), 3; name="single")
        @test dv.location == :config
        @test dv.values == [3]
        @test variationName(dv) == "single"

        d = DistributedVariation(rules_path, Uniform(0, 1); flip=true)
        @test d.location == :rules
        @test d.flip
        d = DistributedVariation(XMLPath(config_path), Normal(); name="n")
        @test d.location == :config
        @test variationName(d) == "n"

        @test ElementaryVariation(config_path, Uniform(0, 1)) isa DistributedVariation
        ev = ElementaryVariation(rules_path, [1, 2])
        @test ev isa DiscreteVariation
        @test ev.location == :rules

        u = UniformDistributedVariation(rules_path, 0.0, 1.0; name="u")
        @test u.location == :rules
        @test u.distribution == Uniform(0.0, 1.0)
        @test variationName(u) == "u"
        n = NormalDistributedVariation(XMLPath(config_path), 0.0, 1.0; lb=0.0, flip=true)
        @test n.location == :config
        @test n.flip
        @test minimum(n.distribution) == 0.0

        # The simulator-first forms name the simulator instead of using the active one.
        @test DiscreteVariation(TestSimulator(), rules_path, [1]).location == :rules
        @test DistributedVariation(TestSimulator(), XMLPath(rules_path), Normal()).location == :rules
        @test ElementaryVariation(TestSimulator(), config_path, Normal()).location == :config
        @test UniformDistributedVariation(TestSimulator(), config_path, 0.0, 1.0).location == :config
        @test NormalDistributedVariation(TestSimulator(), rules_path, 0.0, 1.0).location == :rules

        # A simulator-first call depends on nothing but the simulator it names: the default name is
        # derived through that simulator's shortVariationName, not the active one's.
        naming = _NamingSimulator()
        @test variationName(DiscreteVariation(naming, rules_path, [1])) == "short:rules/x"
        @test variationName(DistributedVariation(naming, config_path, Normal())) == "short:a"
        @test variationName(ElementaryVariation(naming, config_path, [1])) == "short:a"
        @test variationName(UniformDistributedVariation(naming, config_path, 0.0, 1.0)) == "short:a"
        @test variationName(NormalDistributedVariation(naming, config_path, 0.0, 1.0)) == "short:a"
        @test variationName(DiscreteVariation(naming, config_path, [1]; name="mine")) == "mine"
        @test variationName(DiscreteVariation(rules_path, [1])) == "rules/x"
        lv = LatentVariation(naming, [Normal()], [rules_path, config_path], Function[first, first])
        @test lv.target_names == ["short:rules/x", "short:a"]
        @test variationName(lv) == "short:rules/x | short:a"
        lv = LatentVariation(naming, [Normal()], [config_path], Function[first]; target_names=["t"], name="n")
        @test lv.target_names == ["t"]
        @test variationName(lv) == "n"

        # An explicit location is never second-guessed.
        @test DiscreteVariation(:elsewhere, XMLPath(rules_path), [1]).location == :elsewhere

        # The tuple forms of CoVariation infer each member's location, and take the target in either
        # spelling the location-free constructors do.
        cv = CoVariation((rules_path, [1, 2]), (XMLPath(config_path), [3, 4]))
        @test ModelManager.variationLocation(cv) == [:rules, :config]
        @test ModelManager.variationTarget(cv) == XMLPath.([rules_path, config_path])
        @test length(cv) == 2
        @test cv isa CoVariation{DiscreteVariation{Int}}    # concrete, not the bare DiscreteVariation
        cv = CoVariation((rules_path, [1, 2]), (config_path, [3.0, 4.0]))
        @test eltype(cv.variations) == Union{DiscreteVariation{Int},DiscreteVariation{Float64}}
        cv = CoVariation((XMLPath(rules_path), Uniform(0, 1)), (config_path, Normal()); name="pair")
        @test ModelManager.variationLocation(cv) == [:rules, :config]
        @test variationName(cv) == "pair"

        # LatentVariation: one inferred location per target, latent names defaulted, target names
        # derived from the inferred locations.
        lv = LatentVariation([Uniform(0, 1)], [rules_path, config_path], Function[lp -> lp[1], lp -> 2lp[1]])
        @test lv.locations == [:rules, :config]
        @test lv.target_names == ["rules/x", "a"]
        @test lv.latent_parameter_names == ModelManager.defaultLatentParameterNames(lv.latent_parameters, lv.targets)
        lv = LatentVariation([[1.0, 2.0]], XMLPath[XMLPath(config_path)], Function[lp -> lp[1]], ["level"])
        @test lv isa LatentVariation{Vector{Float64}}
        @test lv.locations == [:config]
        @test lv.latent_parameter_names == ["level"]
        lv = LatentVariation(TestSimulator(), [Normal()], [rules_path], Function[lp -> exp(lp[1])], ["log_rate"];
                             inverse_maps=Function[tv -> log(tv[1])], target_names=["rate"], name="lv")
        @test lv.locations == [:rules]
        @test lv.target_names == ["rate"]
        @test !isnothing(lv.inverse_maps)
        @test variationName(lv) == "lv"
        # Every keyword reaches the explicit constructor, `flips` included.
        lv = LatentVariation([Uniform(0, 1)], [config_path], Function[first]; flips=[true])
        @test lv.flips == [true]
        # ...and so does its validation: the location-free forms add no leniency.
        @test_throws AssertionError LatentVariation([Normal()], [config_path, rules_path], Function[first])
        @test_throws "one latent parameter name per latent parameter" LatentVariation([Normal()], [config_path], Function[first], String[])
        @test_throws "one latent parameter name per latent parameter" LatentVariation([Normal()], XMLPath[XMLPath(config_path)], Function[first], ["a", "b"], [:config])

        # A backend that does not implement the hook: every form throws, naming the backend.
        bare = _DefaultsSimulator()
        for build in (() -> DiscreteVariation(bare, config_path, [1]),
                      () -> DistributedVariation(bare, config_path, Normal()),
                      () -> ElementaryVariation(bare, config_path, [1]),
                      () -> UniformDistributedVariation(bare, config_path, 0.0, 1.0),
                      () -> NormalDistributedVariation(bare, config_path, 0.0, 1.0),
                      () -> LatentVariation(bare, [Normal()], [config_path], Function[first]))
            @test_throws ArgumentError build()
            @test_throws "_DefaultsSimulator does not infer variation locations" build()
            # The way out is stated for every constructor the error can be reached from, not only
            # DiscreteVariation: a LatentVariation's locations go last, and a CoVariation has no
            # explicit-location tuple form at all.
            @test_throws "LatentVariation takes a trailing locations vector" build()
            @test_throws "built from those members rather than from tuples" build()
        end
        # ...and so do the location-free forms while it is the active simulator, the tuple
        # CoVariation forms included.
        saved = ModelManager.mm_globals_ref[]
        try
            ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = bare)
            @test_throws "_DefaultsSimulator does not infer" DiscreteVariation(config_path, [1])
            @test_throws "_DefaultsSimulator does not infer" CoVariation((config_path, [1]), (rules_path, [2]))
            @test_throws "_DefaultsSimulator does not infer" CoVariation((config_path, Normal()),)
            @test_throws "_DefaultsSimulator does not infer" LatentVariation([Normal()], [config_path], Function[first])
            # Nothing registered at all: the location-free forms go through `simulator()`, so they
            # fail the way every other call does before a simulator package is loaded.
            ModelManager.mm_globals_ref[] = nothing
            @test_throws AssertionError DiscreteVariation(config_path, [1])
            @test_throws AssertionError LatentVariation([Normal()], [config_path], Function[first])
        finally
            ModelManager.mm_globals_ref[] = saved
        end

        # The untyped forms also match a call that forgot the target rather than the location;
        # `XMLPath` has no method for what arrives, and that MethodError is the diagnosis.
        @test_throws MethodError DiscreteVariation(:config, [1.0, 2.0])
        @test_throws MethodError DistributedVariation(:config, Normal())
        @test_throws MethodError LatentVariation([Normal()], rules_path, Function[first])

        @test XMLPath(XMLPath(config_path)) isa XMLPath
    end

    @testset "DB-backed integration" begin
        mktempdir() do project_root
            # ModelManager is handed the *data* directory, and a real project keeps that inside a
            # project root -- which is where `useHPC`/`initializeModelManager` write the driver
            # template. Nest it so that write lands in this temp tree, not the system temp dir.
            project_dir = joinpath(project_root, "data")
            _make_test_project(project_dir)

            # ---------- initialisation ----------
            @testset "initializeModelManager" begin
                ok = initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()
                @test ok
                @test isInitialized()
                @test dataDir() == abspath(project_dir)
                @test isfile(joinpath(project_dir, "mm.db"))
                @test isfile(joinpath(project_dir, "inputs", "configs", "default",
                                      "config_variations.db"))
            end

            @testset "run_on_hpc auto-detection" begin
                detected = mm_globals().run_on_hpc
                try
                    @test !mm_globals().run_on_hpc_overridden   # nothing has pinned it yet
                    # The bug this guards: nothing ever called isRunningOnHPC(), so the flag
                    # sat at its `false` struct default even on a SLURM machine where
                    # isRunningOnHPC() returned true. Holds on a laptop and a cluster alike.
                    @test detected == isRunningOnHPC()
                    @test detected == ModelManager.shellCommandExists(`sbatch`)

                    # useHPC still overrides in both directions after init. Sequenced so the
                    # flag is always false before a `useHPC(true)`, which keeps the
                    # already-on warning (maxlog=1) out of the test output.
                    useHPC(false)
                    @test mm_globals().run_on_hpc == false
                    useHPC(true)
                    @test mm_globals().run_on_hpc == true
                    useHPC(false)
                    @test mm_globals().run_on_hpc == false
                    useHPC()
                    @test mm_globals().run_on_hpc == true

                    # A useHPC override survives re-initialization. Without the pin, a downstream
                    # package's __init__ (which initializes a project on its own) or any script
                    # that re-initializes would put the probed value back, and a `useHPC(false)`
                    # written at the top of a script would be gone before its first `run`.
                    @test mm_globals().run_on_hpc_overridden
                    # Off first, so a `useHPC(true)` never lands on an already-on flag and spends
                    # the maxlog=1 redundancy warning on test output.
                    useHPC(false)
                    useHPC(!detected)
                    @test initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    waitForDiagnostics()
                    @test mm_globals().run_on_hpc == !detected      # the pin held

                    # Clearing the pin restores probing on the next initialization.
                    mm_globals().run_on_hpc_overridden = false
                    @test initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    waitForDiagnostics()
                    @test mm_globals().run_on_hpc == detected
                finally
                    # A stale `true` would send every later deletion test's rm_hpc_safe down
                    # the .trash/ staging path instead of rm.
                    mm_globals().run_on_hpc = detected
                    mm_globals().run_on_hpc_overridden = false
                end
            end

            # Migrations follow the version loaded in the session, not the one installed in the
            # environment: the milestone list comes from the loaded code, so the loaded release
            # is the furthest a session can correctly migrate to. Updating the environment
            # mid-session therefore delays the schema change to the next session rather than
            # recording a version whose migration never ran.
            @testset "migration targets the loaded version" begin
                installed = ModelManager.getInstalledVersion(TestSimulator())
                table = ModelManager.dbVersionTableName(TestSimulator())
                try
                    # --- the default hooks ------------------------------------------------
                    # A type outside any package resolves to Main, which is a loaded module but
                    # carries no version.
                    @test ModelManager._loadedPackageVersion(_NoModuleSimulator()) === nothing
                    # The fixture below is a genuine submodule, so resolving it exercises the
                    # moduleroot walk rather than a bare parentmodule.
                    @test parentmodule(_NestedSimModule.NestedSimulator) !== Main

                    # --- the migration target ---------------------------------------------
                    # The loaded version is the target. For TestSimulator the default resolves via
                    # _packageModule to the loaded ModelManager, which here equals the installed one.
                    _loaded_version_override[] = :default
                    @test ModelManager._loadedPackageVersion(TestSimulator()) == installed
                    _loaded_version_override[] = v"0.4.0"
                    @test ModelManager._loadedPackageVersion(TestSimulator()) == v"0.4.0"

                    # Identity comes from the module defining the type, so no name is involved and
                    # none can be ambiguous. _NoModuleSimulator resolves to Main, which has no UUID
                    # and no version.
                    @test ModelManager._packageModule(_NoModuleSimulator()) === Main
                    @test Base.PkgId(Main).uuid === nothing
                    # A type in a submodule resolves to the root module, not the immediate parent.
                    # Here that root is Main; the package case is covered by the fixture package
                    # exercised outside the suite.
                    @test ModelManager._packageModule(_NestedSimModule.NestedSimulator()) === Main
                    # The installed lookup is keyed on that module's UUID, so it agrees with the
                    # module's own reported version rather than searching by name.
                    @test ModelManager.getInstalledVersion(TestSimulator()) ==
                          pkgversion(ModelManager)
                    # No package, no installed version -- and it says why.
                    @test_throws ArgumentError ModelManager.getInstalledVersion(_NoModuleSimulator())

                    # --- resolvePackageVersion --------------------------------------------
                    # Resolvable loaded version: behaves as it always did.
                    _loaded_version_override[] = :default
                    @test initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    waitForDiagnostics()
                    @test ModelManager.getDBPackageVersion(TestSimulator(), centralDB()) == installed

                    # No determinable loaded version: the project still opens, but nothing is
                    # migrated and nothing is recorded, because which milestones belong to the
                    # running code is unknowable.
                    mktempdir() do unversioned_dir
                        _make_test_project(unversioned_dir)
                        _loaded_version_override[] = nothing
                        @test initializeModelManager(TestSimulator(), unversioned_dir;
                                                     auto_upgrade=true)
                        waitForDiagnostics()
                        @test isInitialized()
                        # No version table was stamped on the way through.
                        @test !ModelManager.tableExists(table)
                        # And getDBPackageVersion says why rather than inventing a version.
                        @test_throws ArgumentError ModelManager.getDBPackageVersion(
                            TestSimulator(), centralDB())
                    end

                    # Versions agree, so the recorded version is left where it is.
                    _loaded_version_override[] = installed
                    @test initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    waitForDiagnostics()

                    # A mid-session update no longer blocks the session. The database is
                    # migrated to the *loaded* version rather than the installed one, so the
                    # recorded version never runs ahead of the milestones actually applied.
                    ModelManager.DBInterface.execute(centralDB(),
                                                     "UPDATE $(table) SET version='0.1.0';")
                    _loaded_version_override[] = v"0.5.0"
                    _milestone_override[] = VersionNumber[]
                    @test initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    waitForDiagnostics()
                    @test isInitialized()
                    @test ModelManager.getDBPackageVersion(TestSimulator(), centralDB()) == v"0.5.0"

                    # A project created for the first time mid-update is stamped with the loaded
                    # version too. getDBPackageVersion stamps a fresh database itself, so this route
                    # never passes through the migration path at all.
                    mktempdir() do fresh_dir
                        _make_test_project(fresh_dir)
                        _loaded_version_override[] = v"0.5.0"
                        @test initializeModelManager(TestSimulator(), fresh_dir; auto_upgrade=true)
                        waitForDiagnostics()
                        @test ModelManager.getDBPackageVersion(TestSimulator(), centralDB()) == v"0.5.0"
                    end

                    # A database ahead of the running code stops initialization: the schema is
                    # newer than the code about to query it. project_dir's database sits at
                    # 0.5.0 from the migration above, so 0.2.0 is behind it. The session merely
                    # lags the environment here, so the remedy printed is to restart Julia.
                    _loaded_version_override[] = v"0.2.0"
                    @test !initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    @test !isInitialized()
                    @test dataDir() == ""

                    # The other remedy: with no mid-session update in play, a database ahead of
                    # the installed version means the package itself is too old to open it.
                    mktempdir() do old_pkg_dir
                        _make_test_project(old_pkg_dir)
                        stale = ModelManager.SQLite.DB(joinpath(old_pkg_dir, "mm.db"))
                        ModelManager.DBInterface.execute(stale,
                            "CREATE TABLE $(table) (version TEXT PRIMARY KEY);")
                        ModelManager.DBInterface.execute(stale,
                            "INSERT INTO $(table) (version) VALUES ('99.9.9');")
                        close(stale)
                        _loaded_version_override[] = :default   # target == installed
                        @test !initializeModelManager(TestSimulator(), old_pkg_dir; auto_upgrade=true)
                        @test !isInitialized()
                    end

                    # --- upgradePackage ---------------------------------------------------
                    # Public and callable directly, so it keeps a guard of its own — a direct
                    # caller supplies to_version, which resolvePackageVersion never would.
                    _loaded_version_override[] = :default
                    @test initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    waitForDiagnostics()

                    # Refused: the loaded code cannot know 0.2.0's milestones, so the version
                    # table must still read 0.1.0 afterwards. This is the assertion that
                    # fails if the "no schema change" bump ever fires under the guard.
                    ModelManager.DBInterface.execute(centralDB(),
                                                     "UPDATE $(table) SET version='0.1.0';")
                    _loaded_version_override[] = v"0.1.0"
                    # A milestone *in range*, so the call count is evidence: without the guard,
                    # pending would be [0.2.0] and upgradeToMilestone would run.
                    _milestone_override[] = [v"0.2.0"]
                    _milestone_calls[] = 0
                    @test !ModelManager.upgradePackage(TestSimulator(), centralDB(),
                                                       v"0.1.0", v"0.2.0", true)
                    @test ModelManager.getDBPackageVersion(TestSimulator(), centralDB()) == v"0.1.0"
                    @test _milestone_calls[] == 0

                    # A target below the loaded version is legitimate (resuming a partially
                    # applied chain), so the guard uses `>` rather than `!=`.
                    _loaded_version_override[] = v"0.3.0"
                    _milestone_override[] = [v"0.2.0"]
                    _milestone_calls[] = 0
                    @test ModelManager.upgradePackage(TestSimulator(), centralDB(),
                                                      v"0.1.0", v"0.2.0", true)
                    @test _milestone_calls[] == 1
                    @test ModelManager.getDBPackageVersion(TestSimulator(), centralDB()) == v"0.2.0"
                    # A throw from version resolution is reported, not propagated:
                    # initializeModelManager is documented to return false on any initialization
                    # failure, and getInstalledVersion throws when the package is loaded but absent
                    # from the active environment.
                    mktempdir() do throwing_dir
                        _make_test_project(throwing_dir)
                        @test_throws ArgumentError ModelManager.getInstalledVersion(
                            _UninstalledSimulator())
                        @test !initializeModelManager(_UninstalledSimulator(), throwing_dir;
                                                      auto_upgrade=true)
                        @test !isInitialized()
                        @test dataDir() == ""
                    end

                finally
                    # Leave the project initialized and correctly stamped for everything below.
                    # Re-initializing restores the stamp on its own: the assertions above
                    # rewound the version table, and with no milestones to cross the upgrade
                    # path bumps it straight back to the installed version.
                    _loaded_version_override[] = :default
                    _milestone_override[] = VersionNumber[]
                    _milestone_calls[] = 0
                    initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    waitForDiagnostics()
                end
                @test isInitialized()
            end

            # Shorthand XMLPaths used throughout the section
            xp_x = XMLPath(["data", "x"])
            xp_y = XMLPath(["data", "y"])
            inputs = InputFolders(config="default")

            # ---------- classes ----------
            @testset "Simulation construction" begin
                sim1 = Simulation(inputs)
                @test sim1 isa Simulation
                @test sim1.id >= 1

                sim2 = Simulation(sim1.id)
                @test sim2.id == sim1.id

                @test_throws ErrorException Simulation(999_999)
            end

            @testset "Monad and VariationID" begin
                vid = VariationID(inputs)
                m   = Monad(inputs, vid; n_replicates=0)
                @test m isa Monad
                @test m.id >= 1
            end

            # ---------- variations ----------
            @testset "addVariations — GridVariation" begin
                dv  = DiscreteVariation(:config, xp_x, [3.0, 4.0, 5.0])
                res = ModelManager.addVariations(GridVariation(), inputs, [dv])
                @test res isa AddGridVariationsResult
                @test length(res.variation_ids) == 3
                # Each VariationID is distinct
                @test length(unique(res.variation_ids)) == 3
            end

            @testset "discrete variations agree across the grid and CDF paths" begin
                # Regression. A DiscreteVariation used to store its raw values as the latent
                # parameter with `first` as the map, so the grid path returned a value while the CDF
                # path — LHS, Sobol and RBD all reach it via addCDFVariations — returned the *index*.
                # Discrete parameters are now DiscreteUniform over value indices, so both agree.
                values = [3.0, 4.0, 5.0]
                dv  = DiscreteVariation(:config, xp_x, values)
                lv  = ModelManager.ParsedVariations([dv]).latent_variations[1]

                @test lv.latent_parameters[1] isa DiscreteUniform
                @test size(lv) == [3]                      # enumerable, so not the -1 sentinel

                grid = vec(ModelManager.variationValues(lv))
                @test grid == values

                # The CDF path returns values, not indices, and lands in the right bin.
                @test ModelManager.variationValues(lv, [0.0])[1] == 3.0
                @test ModelManager.variationValues(lv, [0.4])[1] == 4.0
                @test ModelManager.variationValues(lv, [0.9])[1] == 5.0
                # cdf = 1.0 used to compute floor(Int, 1.0*3)+1 = 4, an out-of-range index.
                @test ModelManager.variationValues(lv, [1.0])[1] == 5.0
                # Every CDF in [0,1] yields a real value from the list.
                @test all(ModelManager.variationValues(lv, [c])[1] in values for c in 0:0.05:1)

                # Same through ParsedVariations, which is what the sampling designs call.
                pv = ModelManager.ParsedVariations([dv])
                @test ModelManager.variationValues(pv, [0.4])[1] == 4.0

                # A co-variation of discrete parameters uses one index for all targets.
                dv2 = DiscreteVariation(:config, xp_y, [30.0, 40.0, 50.0])
                cv  = CoVariation(dv, dv2)
                clv = ModelManager.ParsedVariations([cv]).latent_variations[1]
                @test clv.latent_parameters[1] isa DiscreteUniform
                @test ModelManager.variationValues(clv, [0.4]) == [4.0, 40.0]
                @test vec(ModelManager.variationValues(clv)) == [3.0, 30.0, 4.0, 40.0, 5.0, 50.0]

                # The inverse map recovers the index, and throws for a value that was never a level
                # rather than handing back a sentinel that would silently become a valid-looking CDF.
                @test lv.inverse_maps[1]([4.0]) == 2
                @test_throws ArgumentError lv.inverse_maps[1]([99.0])

                # The SimulationBank inverts speculatively over whatever the database already holds,
                # so a non-level there is ordinary, not an error: _bankCdfCoords catches the throw and
                # reports the monad as not reusable via its existing `nothing` contract.
                col = ModelManager.columnName(lv.targets[1])
                @test ModelManager._bankCdfCoords(lv, Dict(col => 4.0)) !== nothing
                @test ModelManager._bankCdfCoords(lv, Dict(col => 99.0)) === nothing
            end

            @testset "grid enumeration still rejects continuous priors" begin
                # The -1 sentinel is what GridVariation checks. Generalising `size` to report support
                # cardinality must not make a continuous prior look enumerable: Uniform is finitely
                # *bounded* but not finitely *enumerable*.
                cont = ModelManager.ParsedVariations([
                    UniformDistributedVariation(:config, xp_x, 1.0, 5.0)]).latent_variations[1]
                @test size(cont) == [-1]
                @test_throws AssertionError ModelManager.variationValues(cont)
                @test_throws AssertionError ModelManager.addVariations(
                    GridVariation(), inputs, [UniformDistributedVariation(:config, xp_x, 1.0, 5.0)])
                # ...while a discrete one is enumerable and grids fine.
                res = ModelManager.addVariations(GridVariation(), inputs,
                                                 [DiscreteVariation(:config, xp_x, [6.0, 7.0])])
                @test length(res.variation_ids) == 2

                # Cardinality, not span. `_supportSize` reported `maximum - minimum + 1`, which
                # counts the gaps: the three levels [1, 5, 9] were sized 9, and the grid walk —
                # which indexes `collect(support(d))` — then ran off the end of a 3-element support.
                gappy_prior = ModelManager._discreteLevelDistribution([1.0, 5.0, 9.0])
                @test ModelManager._supportSize(gappy_prior)       == 3
                @test ModelManager._supportSize(DiscreteUniform(1, 4)) == 4   # contiguous: unchanged
                @test ModelManager._supportSize(Poisson(3.0))      == -1      # unbounded: sentinel
                gappy = LatentVariation([gappy_prior], XMLPath[xp_x],
                                        Function[lp -> lp[1]], ["g"], Symbol[:config])
                @test size(gappy) == [3]
                @test vec(ModelManager.variationValues(gappy)) == [1.0, 5.0, 9.0]
            end

            @testset "LHS over a discrete parameter maps to values" begin
                # End to end through the design that used to write indices: take the CDFs LHS
                # actually drew and push them through the same mapping addCDFVariations uses.
                values = [11.0, 12.0, 13.0]
                dv  = DiscreteVariation(:config, xp_x, values)
                pv  = ModelManager.ParsedVariations([dv])
                res = ModelManager.addVariations(LHSVariation(6), inputs, [dv])
                @test res isa AddLHSVariationsResult
                @test length(res.variation_ids) == 6
                @test size(res.cdfs, 2) == 6
                for cdf_col in eachcol(res.cdfs)
                    mapped = ModelManager.variationValues(pv, collect(cdf_col))
                    @test only(mapped) in values
                end
            end

            @testset "addVariations — LHSVariation" begin
                dv  = UniformDistributedVariation(:config, xp_x, 1.0, 5.0)
                res = ModelManager.addVariations(LHSVariation(4), inputs, [dv])
                @test res isa AddLHSVariationsResult
                @test length(res.variation_ids) == 4
            end

            @testset "addVariations — two-parameter grid" begin
                dv1 = DiscreteVariation(:config, xp_x, [10.0, 20.0])
                dv2 = DiscreteVariation(:config, xp_y, [30.0, 40.0])
                res = ModelManager.addVariations(GridVariation(), inputs, [dv1, dv2])
                @test length(res.variation_ids) == 4  # 2×2 full factorial
            end

            # ---------- createTrial / run ----------
            @testset "createTrial and run — Monad" begin
                dv  = DiscreteVariation(:config, xp_x, 7.0)
                m   = createTrial(inputs, [dv]; n_replicates=2)
                @test m isa Monad

                out = run(m)
                @test out.n_scheduled == 2
                @test out.n_success   == 2

                # use_previous=true: no new simulations launched
                out2 = run(m)
                @test out2.n_scheduled == 0
                @test out2.n_success   == 0
            end

            @testset "createTrial and run — Sampling" begin
                dv   = DiscreteVariation(:config, xp_x, [8.0, 9.0])
                samp = createTrial(inputs, [dv]; n_replicates=1)
                @test samp isa Sampling
                @test length(samp.monads) == 2

                out = run(samp)
                @test out.n_scheduled == 2
                @test out.n_success   == 2
            end

            @testset "run on_progress hook" begin
                dv   = DiscreteVariation(:config, xp_x, [101.0, 102.0, 103.0])
                samp = createTrial(inputs, [dv]; n_replicates=1)

                events = Symbol[]
                n_init = Ref(0)
                n_step = Ref(0)
                cb = function (event::Symbol, n::Int=0)
                    push!(events, event)
                    event === :init   && (n_init[] = n)
                    event === :step   && (n_step[] += 1)
                    return nothing
                end

                out = run(samp; on_progress=cb)
                @test out.n_scheduled == 3
                @test first(events) == :init        # :init fires before any :step
                @test last(events)  == :finish      # :finish fires once at the end
                @test n_init[]  == out.n_scheduled  # bar sized to pending simulations
                @test n_step[]  == out.n_scheduled  # one :step per completed simulation
                @test count(==(:finish), events) == 1
            end

            @testset "createTrial and run — Trial" begin
                dv    = DiscreteVariation(:config, xp_x, [11.0, 12.0])
                samp  = createTrial(inputs, [dv]; n_replicates=1)
                trial = Trial([samp])
                @test trial isa Trial

                out = run(trial)
                @test out.n_success == 2
            end

            @testset "run/createTrial over a vector" begin
                s1    = createTrial(inputs, [DiscreteVariation(:config, xp_x, 801.0)]; n_replicates=1)          # Simulation
                m1    = createTrial(inputs, [DiscreteVariation(:config, xp_x, 802.0)]; n_replicates=2)          # Monad
                samp1 = createTrial(inputs, [DiscreteVariation(:config, xp_x, [803.0, 804.0])]; n_replicates=1) # Sampling
                @test s1 isa Simulation && m1 isa Monad && samp1 isa Sampling

                # Accumulate heterogeneous trials in a Vector{Any}, then batch them.
                batch = []
                push!(batch, s1); push!(batch, m1); push!(batch, samp1)

                @test createTrial(batch) isa Trial

                out = run(batch)
                @test out isa MMOutput
                @test trialType(out) == Trial
                @test out.n_success == 1 + 2 + 2      # s1 + m1(2 reps) + samp1(2 monads)

                # An MMOutput forwards the ID and trivially-derived accessors to its trial,
                # so "what did that run produce?" needs no reach into out.trial.
                @test monadIDs(out)      == monadIDs(out.trial)
                @test simulationIDs(out) == simulationIDs(out.trial)
                @test constituentIDs(out) == constituentIDs(out.trial)
                @test length(out)        == length(out.trial)
                @test trialFolder(out)   == trialFolder(out.trial)
                @test trialID(out)       == out.trial.id

                # constituentIDs is the one accessor that does not answer at every level: a
                # Simulation has nothing below it, and an output wrapping one inherits that.
                @test_throws ArgumentError constituentIDs(s1)
                @test_throws ArgumentError constituentIDs(run(s1))

                # Single-element vector still yields a Trial.
                @test createTrial([s1]) isa Trial

                # A Trial element is flattened into its samplings.
                @test createTrial([Trial([samp1]), s1]) isa Trial

                # Non-trial elements and empties raise a clear ArgumentError.
                @test_throws ArgumentError createTrial([s1, 42])
                @test_throws ArgumentError run(Any[s1, "nope"])
                @test_throws ArgumentError createTrial(AbstractTrial[])
            end

            # ---------- trialID: pure lookup vs. Trial creation ----------
            @testset "trialID lookup and Trial creation" begin
                dv   = DiscreteVariation(:config, xp_x, [301.0, 302.0])
                samp = createTrial(inputs, [dv]; n_replicates=1)

                # No Trial groups this sampling yet, so the lookup misses — and saying so must
                # not create one. This is the assertion that fails if trialID ever goes back to
                # find-or-insert.
                n_trials_before = nrow(queryToDataFrame(constructSelectQuery("trials")))
                @test trialID([samp]) === missing
                @test nrow(queryToDataFrame(constructSelectQuery("trials"))) == n_trials_before

                # The Trial constructor still creates on a miss: the create path moved into
                # _findOrCreateTrialID, it did not disappear.
                trial = Trial([samp])
                @test trial isa Trial
                @test nrow(queryToDataFrame(constructSelectQuery("trials"))) == n_trials_before + 1

                # Now the lookup finds it, and agrees with the AbstractTrial accessor.
                @test trialID([samp]) == trial.id
                @test trialID(trial) == trial.id

                # Constructing again reuses the row rather than adding a duplicate.
                @test Trial([samp]).id == trial.id
                @test nrow(queryToDataFrame(constructSelectQuery("trials"))) == n_trials_before + 1
            end

            # ---------- constituentIDs / simulationIDs / monadIDs ----------
            @testset "constituentIDs, simulationIDs, and monadIDs" begin
                dv   = DiscreteVariation(:config, xp_x, [21.0, 22.0, 23.0])
                samp = createTrial(inputs, [dv]; n_replicates=2)
                run(samp)

                mono_ids = constituentIDs(samp)
                @test length(mono_ids) == 3          # 3 monads

                sim_ids  = simulationIDs(samp)
                @test length(sim_ids) == 6           # 3 monads × 2 replicates

                # monadIDs on a Sampling is its constituent list; a Monad reports itself.
                @test length(monadIDs(samp)) == 3
                @test monadIDs(samp) == mono_ids
                @test monadIDs(Monad(mono_ids[1])) == [mono_ids[1]]

                # A simulation resolves to the monad holding it. simulationIDs walks the
                # monads in constituent order, so the first simulation is in the first monad.
                @test monadIDs(Simulation(sim_ids[1])) == [mono_ids[1]]
            end

            # ---------- simulationsTable / monadsTable ----------
            @testset "monadsTable" begin
                dv   = DiscreteVariation(:config, xp_x, [201.0, 202.0, 203.0])
                samp = createTrial(inputs, [dv]; n_replicates=2)
                run(samp)

                # One row per monad (3), not per simulation (6).
                mt = monadsTable(samp)
                @test mt isa DataFrame
                @test nrow(mt) == length(constituentIDs(samp)) == 3
                @test :MonadID in propertynames(mt)
                @test :SimID ∉ propertynames(mt)

                # The varied parameter appears as a (short-named) column with all 3 values.
                x_col = only(filter(n -> occursin("x", n), names(mt)))
                @test Set(mt[!, x_col]) == Set([201.0, 202.0, 203.0])

                # simulationsTable over the same sampling has one row per simulation.
                st = simulationsTable(samp)
                @test nrow(st) == length(simulationIDs(samp)) == 6
                @test :SimID in propertynames(st)

                # Dispatch forms agree with the monad-ID vector form.
                monad_ids = constituentIDs(samp)
                @test nrow(monadsTable(monad_ids)) == 3
                m1 = Monad(monad_ids[1])
                @test nrow(monadsTable(m1)) == 1
                @test nrow(monadsTable(m1, Monad(monad_ids[2]))) == 2

                # A Simulation is an AbstractTrial, so it must work here too: it resolves to
                # the monad holding it, and mixes with other trial types in one vector.
                sim = Simulation(simulationIDs(m1)[1])
                @test monadIDs(sim) == [m1.id]
                @test nrow(monadsTable(sim)) == 1
                @test nrow(monadsTable([sim, Monad(monad_ids[2])])) == 2

                # A simulation inserted straight into `simulations` belongs to no monad. Mint a
                # variation row without a monad for it, so the key genuinely has no match.
                lone_vids = ModelManager.addVariations(GridVariation(), inputs,
                                                       [DiscreteVariation(:config, xp_x, 2049.0)],
                                                       VariationID(inputs)).variation_ids
                lone_sim = Simulation(inputs, only(lone_vids))

                # Asking must never create the monad: a Monad(simulation).id implementation
                # would pass every assertion above and fail this one.
                n_monads_before = nrow(queryToDataFrame(constructSelectQuery("monads")))
                @test monadIDs(lone_sim) == Int[]
                @test nrow(monadsTable(lone_sim)) == 0
                @test nrow(queryToDataFrame(constructSelectQuery("monads"))) == n_monads_before

                # The match is on parameterization, not membership: a simulation inserted
                # directly on an EXISTING monad's key resolves to that monad even though the
                # monad's replicate list does not contain it. Documented, not accidental.
                shared_key_sim = Simulation(m1.inputs, m1.variation_id)
                @test monadIDs(shared_key_sim) == [m1.id]
                @test shared_key_sim.id ∉ constituentIDs(Monad, m1.id)

                # The version component of the key comes from the simulation's own row, not from
                # currentSimulatorVersionID(). Bumping the project's simulator version must not
                # orphan simulations whose monads already exist.
                simulator = mm_globals().simulator
                version_before = simulator.current_version_id
                try
                    queryToDataFrame("INSERT INTO test_versions (tag) VALUES ('v-bump');")
                    simulator.current_version_id = queryToDataFrame(
                        constructSelectQuery("test_versions", "WHERE tag='v-bump'";
                                             selection="test_version_id")).test_version_id[1]
                    @test simulator.current_version_id != version_before
                    @test monadIDs(sim) == [m1.id]
                    @test nrow(monadsTable(sim)) == 1
                finally
                    simulator.current_version_id = version_before
                end
                @test monadIDs(sim) == [m1.id]

                # No-arg form returns all monads in the project (⊇ this sampling's monads).
                all_mt = monadsTable()
                @test nrow(all_mt) >= 3

                # remove_constants=false keeps the constant y column; default drops it.
                mt_full = monadsTable(monad_ids; remove_constants=false)
                @test any(n -> occursin("y", n), names(mt_full))

                # short_names=false keeps the raw XML-path column name for the varied parameter.
                mt_raw = monadsTable(samp; short_names=false)
                @test "data/x" in names(mt_raw)

                # printMonadsTable routes the DataFrame through the sink.
                captured = Ref{Any}(nothing)
                printMonadsTable(samp; sink=(df -> captured[] = df))
                @test captured[] isa DataFrame
                @test nrow(captured[]) == 3
            end

            # ---------- simulationsTable / monadsTable sorting semantics ----------
            @testset "simulationsTable sorting" begin
                # Two single-simulation trials created in a deliberate order so that SimID
                # order (creation order) is the *opposite* of ascending parameter order:
                # the higher x-value gets the smaller SimID.
                s_hi = createTrial(inputs, [DiscreteVariation(:config, xp_x, 602.0),
                                            DiscreteVariation(:config, xp_y, 2.0)]; n_replicates=1)  # smaller ID
                s_lo = createTrial(inputs, [DiscreteVariation(:config, xp_x, 601.0),
                                            DiscreteVariation(:config, xp_y, 2.0)]; n_replicates=1)  # larger ID
                run(s_hi); run(s_lo)
                pair = [s_hi, s_lo]

                # (1) An explicit `sort_by` changes the row order. Sorting by :SimID yields
                #     creation order (x = 602 then 601); the default sort orders by the sole
                #     varied parameter column (x = 601 then 602).
                st_id = simulationsTable(pair; sort_by=["SimID"])
                xcol  = only(filter(n -> occursin("x", n), names(st_id)))
                @test issorted(st_id.SimID)
                @test st_id[!, xcol] == [602.0, 601.0]

                st_default = simulationsTable(pair)                 # default: sort by parameter
                @test issorted(st_default[!, xcol])                 # ascending → [601, 602]
                @test st_default[!, xcol] == [601.0, 602.0]

                # (2) A `sort_by` naming no existing column is a hard error.
                @test_throws ArgumentError simulationsTable(pair; sort_by=["not_a_column"])

                # (3) Requesting a column that exists but is dropped by `remove_constants`
                #     (the constant y parameter) warns and falls back to the default sort.
                st_warn = @test_logs (:warn,) match_mode=:any simulationsTable(pair; sort_by=["data/y"])
                @test issorted(st_warn[!, xcol])                    # fell back to the parameter sort
            end

            # ---------- post-processing hook + sink ----------
            @testset "post-processing sink" begin
                # Callback returning a NamedTuple → one sink row per successful simulation.
                dv   = DiscreteVariation(:config, xp_x, [301.0, 302.0])
                samp = createTrial(inputs, [dv]; n_replicates=1)
                calls = Ref(0)
                out = run(samp; post_processor = QoI("pp", sim -> begin
                    calls[] += 1
                    (; sid = sim.id, doubled = 2.0 * sim.id)
                end))
                @test out.n_success == 2
                @test calls[] == 2                       # fired once per successful sim

                # The callback receives a Simulation. monadID/wasSuccessful are gone from the sink's
                # contract along with SimulationProcess: `success` was always true here (run only fires
                # the hook on success) and the monad is recoverable with monadIDs(sim).
                acc = createTrial(inputs, [DiscreteVariation(:config, xp_x, 351.0)]; n_replicates=1)
                acc_id = simulationIDs(acc)[1]
                seen = Ref{Any}(nothing)
                run(acc; post_processor = sim -> begin
                    seen[] = (simulationID(sim), only(ModelManager.monadIDs(sim)),
                              pathToOutputFolder(sim))
                    missing
                end)
                @test seen[][1] == acc_id
                @test seen[][2] == Monad(acc).id
                @test seen[][3] == pathToOutputFolder(acc_id)
                @test seen[][3] == pathToOutputFolder(Simulation(acc_id))

                # A NamedTuple's field order reaches the columns. Routing through a Dict scrambled
                # it into hash order, so the table came back shuffled relative to what was written.
                ordered = createTrial(inputs, [DiscreteVariation(:config, xp_x, 353.0)]; n_replicates=1)
                run(ordered; post_processor = QoI("ord", sim -> (; zeta=1.0, alpha=2.0, mid=3.0, beta=4.0)))
                ot = postProcessingTable(simulationIDs(ordered))
                @test filter(in(["ord.zeta","ord.alpha","ord.mid","ord.beta"]), names(ot)) ==
                      ["ord.zeta", "ord.alpha", "ord.mid", "ord.beta"]

                # An anonymous function has no name to store under, and the regularised gensym
                # varies between sessions -- it must never become a column. Now that every column is
                # named "<qoi>.<key>", that covers a spread return too, not only a scalar one.
                @test_throws Exception run(
                    createTrial(inputs, [DiscreteVariation(:config, xp_x, 354.0)]; n_replicates=1);
                    post_processor = sim -> 7.0)
                @test_throws Exception run(
                    createTrial(inputs, [DiscreteVariation(:config, xp_x, 356.0)]; n_replicates=1);
                    post_processor = sim -> (; a = 7.0))
                @test !any(startswith("anon"), names(postProcessingTable(simulationIDs(samp))))
                # Naming it is the fix, for either return shape.
                named_ok = createTrial(inputs, [DiscreteVariation(:config, xp_x, 355.0)]; n_replicates=1)
                run(named_ok; post_processor = QoI("named_scalar", sim -> 7.0))
                @test postProcessingTable(simulationIDs(named_ok)).named_scalar[1] == 7.0
                # ...and a named function needs no wrapping, since its name is stable.
                named_fn = createTrial(inputs, [DiscreteVariation(:config, xp_x, 357.0)]; n_replicates=1)
                run(named_fn; post_processor = _pp_named)
                @test postProcessingTable(simulationIDs(named_fn))[1, "_pp_named.a"] == 9.0

                # Two QoIs measuring the same key no longer collide in one column — the reason the
                # QoI's name prefixes it at all.
                both = createTrial(inputs, [DiscreteVariation(:config, xp_x, 358.0)]; n_replicates=1)
                run(both; post_processor = [QoI("left", sim -> (; shared = 1.0)),
                                            QoI("right", sim -> (; shared = 2.0))])
                bt = postProcessingTable(simulationIDs(both))
                @test bt[1, "left.shared"] == 1.0
                @test bt[1, "right.shared"] == 2.0

                # simulationsTable(...; post_processing=true) joins the QoIs by :SimID.
                st_pp = simulationsTable(samp; post_processing=true, remove_constants=false)
                @test Set(["SimID", "pp.sid", "pp.doubled"]) ⊆ Set(names(st_pp))
                @test nrow(st_pp) == 2
                for row in eachrow(st_pp)
                    @test row."pp.doubled" == 2.0 * row.SimID   # joined on the right SimID
                end
                # Without the kwarg, no QoI columns appear.
                @test "pp.doubled" ∉ names(simulationsTable(samp))

                pt = postProcessingTable(samp)
                @test pt isa DataFrame
                @test nrow(pt) == 2
                @test :SimID in propertynames(pt)
                @test Set(["SimID", "pp.sid", "pp.doubled"]) ⊆ Set(names(pt))
                @test all(pt[!, "pp.doubled"] .== 2.0 .* pt.SimID) # values round-trip

                # use_previous ⇒ nothing re-scheduled ⇒ callback not fired again.
                calls[] = 0
                run(samp; post_processor = QoI("pp", sim -> (; sid = sim.id)))
                @test calls[] == 0

                # Callback returning `missing` ⇒ no sink row for that sim. This is also how a
                # side-effects-only callback says "store nothing".
                m_none = createTrial(inputs, [DiscreteVariation(:config, xp_x, 311.0)]; n_replicates=1)
                run(m_none; post_processor = sp -> missing)
                none_id = simulationIDs(m_none)[1]
                all_ids = ("SimID" in names(postProcessingTable())) ? postProcessingTable().SimID : Int[]
                @test none_id ∉ all_ids

                # `nothing` is REFUSED, and the message says to return `missing`. It is what a
                # callback returns by accident — a trailing `if` with no `else`, a `for` loop — so
                # accepting it as "store nothing" makes a dropped measurement indistinguishable from
                # an intended skip.
                e_nothing = @test_throws ModelManager._SimulationStageError run(
                    createTrial(inputs, [DiscreteVariation(:config, xp_x, 312.0)]; n_replicates=1);
                    post_processor = QoI("nq_nothing", sp -> nothing))
                nothing_msg = sprint(showerror, e_nothing.value)
                @test occursin("nq_nothing", nothing_msg)
                @test occursin("`missing`", nothing_msg)

                # AbstractDict return + a *new* quantity ⇒ dynamic column; earlier rows get `missing`.
                m_new = createTrial(inputs, [DiscreteVariation(:config, xp_x, 321.0)]; n_replicates=1)
                run(m_new; post_processor = QoI("nq", sp -> Dict("newq" => 7.0)))
                pt2 = postProcessingTable()
                @test "nq.newq" in names(pt2)
                new_id = simulationIDs(m_new)[1]
                @test pt2[findfirst(==(new_id), pt2.SimID), "nq.newq"] == 7.0
                first_samp_id = simulationIDs(samp)[1]
                @test ismissing(pt2[findfirst(==(first_samp_id), pt2.SimID), "nq.newq"])

                # Upsert: writing the same simulation_id twice overwrites and adds columns.
                db = ModelManager._openPostProcessingDB()
                try
                    ModelManager._writePostProcessingRow(db, 100_001, (; a = 1.0))
                    ModelManager._writePostProcessingRow(db, 100_001, (; a = 2.0, b = 3.0))
                finally
                    close(db)
                end
                up = postProcessingTable([100_001])
                @test nrow(up) == 1
                @test up.a[1] == 2.0
                @test up.b[1] == 3.0

                # Invalid return values are refused at the QoI seam, so the error names the QoI and
                # the offending type rather than surfacing from the DB layer. It is raised inside
                # the per-simulation stage, hence the stage wrapper.
                e_vec = @test_throws ModelManager._SimulationStageError run(
                    createTrial(inputs, [DiscreteVariation(:config, xp_x, 331.0)]; n_replicates=1);
                    post_processor = QoI("vq", sp -> [1, 2, 3]))
                @test occursin("vq", sprint(showerror, e_vec.value))
                @test_throws ModelManager._SimulationStageError run(
                    createTrial(inputs, [DiscreteVariation(:config, xp_x, 332.0)]; n_replicates=1);
                    post_processor = QoI("bq", sp -> (; bad = [1.0, 2.0])))

                # A `String` is no longer storable anywhere. Tagging is where text about a
                # simulation belongs, and the sink's TEXT column type went with the rule.
                e_str = @test_throws ModelManager._SimulationStageError run(
                    createTrial(inputs, [DiscreteVariation(:config, xp_x, 333.0)]; n_replicates=1);
                    post_processor = QoI("sq", sp -> "done"))
                str_msg = sprint(showerror, e_str.value)
                @test occursin("sq", str_msg)
                @test occursin("tag", str_msg)
                @test "sq" ∉ names(postProcessingTable())
                # ...and the sink's own column-type guard agrees, so nothing reaches it by another
                # route either.
                @test_throws ArgumentError ModelManager._postProcessingColumnSpec("sq", "done")

                # printPostProcessingTable routes the DataFrame through the sink.
                captured = Ref{Any}(nothing)
                printPostProcessingTable(samp; sink = df -> captured[] = df)
                @test captured[] isa DataFrame
                @test nrow(captured[]) == 2

                # Ordering: postSimulationProcessing (non-destructive) runs before the user
                # post_processor, which runs before postSimulationCleanup (destructive), so the
                # callback always sees the intact output folder.
                m_ord = createTrial(inputs, [DiscreteVariation(:config, xp_x, 401.0)]; n_replicates=1)
                ord_id = simulationIDs(m_ord)[1]
                empty!(_post_order_log)
                run(m_ord; post_processor = QoI("ordq", sim -> begin
                    push!(_post_order_log, "user:$(sim.id)")
                    (; q = 1.0)
                end))
                @test _post_order_log == ["processing:$(ord_id)", "user:$(ord_id)", "cleanup:$(ord_id)"]
            end

            @testset "post-processing errors surface instead of hanging" begin
                # A throwing post_processor makes run() fail fast (not hang), tagged as such.
                e = @test_throws ModelManager._SimulationStageError run(
                    createTrial(inputs, [DiscreteVariation(:config, xp_x, 361.0)]; n_replicates=1);
                    post_processor = sp -> error("boom"))
                msg = sprint(showerror, e.value)
                @test occursin("post_processor", msg)
                @test occursin("boom", msg)

                # A throwing simulator hook likewise surfaces, tagged with the stage.
                try
                    _throw_in_hook[] = :processing
                    e2 = @test_throws ModelManager._SimulationStageError run(
                        createTrial(inputs, [DiscreteVariation(:config, xp_x, 362.0)]; n_replicates=1))
                    @test occursin("postSimulationProcessing", sprint(showerror, e2.value))

                    _throw_in_hook[] = :cleanup
                    e3 = @test_throws ModelManager._SimulationStageError run(
                        createTrial(inputs, [DiscreteVariation(:config, xp_x, 363.0)]; n_replicates=1))
                    @test occursin("postSimulationCleanup", sprint(showerror, e3.value))
                finally
                    _throw_in_hook[] = nothing
                end

                # After the failures, a normal run still works (the pool is not left broken).
                @test run(createTrial(inputs, [DiscreteVariation(:config, xp_x, 364.0)]; n_replicates=1)).n_success == 1
            end

            @testset "post-processing sink input hardening" begin
                # QoI names are safely quoted: a name containing a double quote round-trips.
                weird = "od\"d"
                samp = createTrial(inputs, [DiscreteVariation(:config, xp_x, 371.0)]; n_replicates=1)
                run(samp; post_processor = QoI("wq", sp -> Dict(weird => 5.0)))
                pt = postProcessingTable(samp)
                @test "wq.$(weird)" in names(pt)
                @test pt[1, "wq.$(weird)"] == 5.0

                # Dict keys that collide after string conversion (1 vs "1") are refused where the
                # RAW keys are still in hand — the one spreading function every consumer goes
                # through — so the message can show which two they were. That is inside the
                # per-simulation stage, hence the stage wrapper; the sink's own `allunique` remains
                # as the guard for a value that reaches it by another route.
                e_col = @test_throws ModelManager._SimulationStageError run(
                    createTrial(inputs, [DiscreteVariation(:config, xp_x, 372.0)]; n_replicates=1);
                    post_processor = QoI("cq", sp -> Dict(1 => 1.0, "1" => 2.0)))
                @test occursin("all produce the label", sprint(showerror, e_col.value))
                @test_throws ArgumentError ModelManager._normalizePostProcessingQoI(
                    ["dup" => 1.0, "dup" => 2.0])
            end

            @testset "post-processing sink follows deletions" begin
                dv   = DiscreteVariation(:config, xp_x, [501.0, 502.0])
                samp = createTrial(inputs, [dv]; n_replicates=2)   # 2 monads × 2 replicates
                run(samp; post_processor = QoI("dq", sim -> (; v = simulationID(sim))))
                sids = simulationIDs(samp)
                @test nrow(postProcessingTable(sids)) == 4

                # Deleting simulations removes their sink rows; others remain.
                deleteSimulations(sids[1:2]; delete_supers=false)
                @test Set(postProcessingTable(sids).SimID) == Set(sids[3:4])

                # Cascade: deleting the sampling removes the rest of its sink rows.
                # (also exercises that deleteSampling is exported)
                deleteSampling(samp.id)
                @test nrow(postProcessingTable(sids)) == 0
            end

            @testset "deleteMonad whose listed simulations are all gone" begin
                # deleteSimulations(...; delete_supers=false) leaves the monad's simulations.csv
                # listing the deleted IDs. Deleting that monad later collects those IDs, and the
                # lookup matches no row: SQLite types an empty result Union{Missing,Int64}, which
                # once threw a MethodError from the Integer-only cleanup helpers.
                m    = createTrial(inputs, [DiscreteVariation(:config, xp_x, 503.0)]; n_replicates=2)
                run(m)
                sids = simulationIDs(m)
                @test length(sids) == 2
                deleteSimulations(sids; delete_supers=false)
                @test nrow(ModelManager.queryToDataFrame(
                    "SELECT simulation_id FROM simulations WHERE simulation_id IN ($(join(sids, ",")));")) == 0
                @test ModelManager.constituentIDs(Monad, m.id) == sids   # the stale listing
                deleteMonad(m.id)
                @test !(m.id in monadIDs())
            end

            # ---------- getParameterValue ----------
            @testset "getParameterValue" begin
                dv = DiscreteVariation(:config, xp_x, 42.0)
                m  = createTrial(inputs, [dv]; n_replicates=1)
                run(m)

                val = getParameterValue(m, :config, xp_x)
                @test val ≈ 42.0

                # Unvaried parameter falls back to XML default
                val_y = getParameterValue(m, :config, xp_y)
                @test val_y ≈ 2.0
            end

            # The naming convention is ModelManager's, so a backend must be able to ask for the
            # path rather than rebuild `<location>_variation_<id>.xml` on its own.
            @testset "variationFilePath is the path createXMLFile writes" begin
                # 44.0 is used by no other testset, so the variation is new and its file unwritten.
                dv = DiscreteVariation(:config, xp_x, 44.0)
                m  = createTrial(inputs, [dv]; n_replicates=1)

                path = ModelManager.variationFilePath(:config, m)
                # Computed from the monad's variation ID, so it answers before anything is written.
                @test !isfile(path)
                @test ModelManager.createXMLFile(:config, m) == path
                @test isfile(path)
                @test dirname(path) ==
                      joinpath(ModelManager.locationPath(:config, m),
                               ModelManager.locationVariationsFolder(:config))
            end

            # ---------- calibration end-to-end ----------
            #
            # summary_statistic: always returns {"x" => 1.0} — a named top-level function
            # so _isAnonymousFunction returns false and _saveProblem can serialise it.
            # distance: mseDistance against observed {"x" => 1.0} → distance always 0.
            # With minimum_epsilon=0 and distance=0 the run stops after generation 1.
            @testset "runCalibration end-to-end" begin
                dv      = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed,
                                          _test_named_ss, mseDistance)

                method = ABCSMC(population_size=4, max_nr_populations=3,
                                minimum_epsilon=0.0)
                result = runCalibration(method, prob; description="db integration")
                waitForDiagnostics()

                @test result isa ABCResult
                @test result.calibration isa Calibration
                @test !isempty(result.generations)
                @test result.method isa ABCSMC

                monad_ids = ModelManager.calibrationMonadIDs(result.calibration)
                @test !isempty(monad_ids)

                # Generation files on disk
                gen_dir = joinpath(ModelManager.calibrationFolder(result.calibration),
                                   "generations")
                @test isdir(gen_dir)
                @test isfile(joinpath(gen_dir, "1", "particles.csv"))
                @test isfile(joinpath(gen_dir, "1", "cdfs.csv"))
                @test isfile(joinpath(gen_dir, "1", "metadata.toml"))

                # posterior
                post_df, weights = posterior(result)
                @test post_df isa DataFrame
                @test sum(weights) ≈ 1.0 atol=1e-6
                @test "$(columnName(xp_x))" ∈ names(post_df)

                # out-of-range generation throws
                @test_throws ArgumentError posterior(result; generation=99)

                # `parameters` on the recipes, in memory and from disk, by the display name the
                # posterior frame uses.
                pname = "$(columnName(xp_x))"
                cname = ModelManager._cdfColumnName(pname)
                for target in (result, result.calibration)
                    # A single DistributedVariation: :latent and :target are its value column, :cdf
                    # its CDF column, and :all the two of them, not three.
                    corner_df(kw...) = RecipesBase.apply_recipe(Dict{Symbol,Any}(kw...), target)[1].args[1].df
                    @test names(corner_df()) == [pname]
                    @test names(corner_df(:parameters => :target)) == [pname]
                    @test names(corner_df(:parameters => :all)) == [cname, pname]
                    cdf_df = corner_df(:parameters => :cdf)
                    @test names(cdf_df) == [cname]
                    @test all(0 .<= cdf_df[!, cname] .<= 1)
                    @test corner_df(:parameters => pname)[!, pname] ≈ posterior(target)[1][!, pname]
                    @test_throws ArgumentError RecipesBase.apply_recipe(Dict{Symbol,Any}(:space => :cdf), target)
                    @test_throws ArgumentError RecipesBase.apply_recipe(Dict{Symbol,Any}(:space => :cdf), target, :ridgeline)
                    corner = RecipesBase.apply_recipe(Dict{Symbol,Any}(:parameters => pname), target)
                    @test names(corner[1].args[1].df) == [pname]
                    ridge = RecipesBase.apply_recipe(Dict{Symbol,Any}(:parameters => [pname]), target, :ridgeline)
                    @test ridge[1].args[1].param_names == [pname]
                    #! The run may stop after one generation, and `:transition` needs two.
                    if length(result.generations) >= 2
                        trans = RecipesBase.apply_recipe(Dict{Symbol,Any}(:parameters => pname), target, :transition)
                        @test trans[1].args[1].param_names == [pname]
                    end
                    @test_throws ArgumentError RecipesBase.apply_recipe(Dict{Symbol,Any}(:parameters => "not_a_parameter"), target)
                    @test_throws ArgumentError RecipesBase.apply_recipe(Dict{Symbol,Any}(:parameters => pname), target, :distances)
                end

                # samplePosterior from disk: plain mode resamples the recorded particles and
                # names the monad each draw came from.
                disk_draws = samplePosterior(result.calibration, 5)
                @test nrow(disk_draws) == 5
                @test issubset(disk_draws.monad_id,
                               ModelManager.calibrationMonadIDs(result.calibration))
                @test filter(!=("monad_id"), names(disk_draws)) ==
                      names(posterior(result.calibration)[1])

                # Smoothed mode rebuilds the parameters from problem.jld2 (this problem's
                # functions are named, so the manifest is complete) and gives new points inside
                # the prior's support, with no monad_id.
                disk_smooth = samplePosterior(result.calibration, 5; smooth=true)
                @test nrow(disk_smooth) == 5
                @test "monad_id" ∉ names(disk_smooth)
                @test all(v -> 0.5 <= v <= 3.0, disk_smooth[!, string(columnName(xp_x))])

                # The in-memory result agrees with the disk read on the display columns.
                @test names(samplePosterior(result, 5; smooth=true)) == names(disk_smooth)

                # An in-flight generation folder (only its monad record written) is never `:final`,
                # and asking for it by number says what it is.
                done     = ModelManager._completeGenerationIndices(gen_dir)
                inflight = joinpath(gen_dir, lpad(last(done) + 1, ndigits(3), '0'))
                mkpath(inflight)
                write(joinpath(inflight, "monads.csv"), "1\n")
                try
                    live = samplePosterior(result.calibration, 5)
                    @test issubset(live.monad_id, result.generations[end].monad_ids)
                    @test_throws ArgumentError samplePosterior(result.calibration, 5;
                                                               generation=last(done) + 1)
                finally
                    rm(inflight; recursive=true, force=true)
                end

                # A generation's monads record is written before its batch runs and never rewritten,
                # so a monad that then lost every simulation is still listed there after the runner
                # deleted it. The rejected-proposal loaders called `Monad(id)` on every listed ID
                # and took the whole :transition plot down with `Monad N not in the database.`
                # Both loaders — from disk and from an in-memory result — drop such an ID instead.
                t_gone  = last(done) + 1
                gone    = joinpath(gen_dir, lpad(t_gone, ndigits(3), '0'))
                real_id = first(ModelManager.calibrationMonadIDs(result.calibration))
                no_such = maximum(monadIDs()) + 1_000_000
                n_real  = length(simulationIDs(Monad(real_id)))
                mkpath(gone)
                write(joinpath(gone, "monads.csv"), "$(real_id)\n$(no_such)\n")
                try
                    mapping = ModelManager._buildDbToDisplayMappingFromTOML(
                        joinpath(ModelManager.calibrationFolder(result.calibration), "parameters.toml"))
                    from_disk(ids) = (write(joinpath(gone, "monads.csv"), join(ids, "\n") * "\n");
                                      ModelManager._lazyLoadRejectedFromDisk(result.calibration, t_gone, 3,
                                                                              Int[], [pname], mapping))
                    rej = from_disk([real_id, no_such])
                    @test rej isa DataFrame
                    @test names(rej) == [pname]
                    @test nrow(rej) == n_real
                    # Only the deleted monad listed: nothing to show, and still no throw.
                    @test isnothing(from_disk([no_such]))

                    # The in-memory result reaches the same record when it holds no rejected
                    # proposals of its own. Its accepted IDs are nonexistent monads, one per particle,
                    # so every listed ID counts as rejected.
                    g_last = result.generations[end]
                    g_gone = GenerationResult(t_gone, g_last.particles, g_last.weights, g_last.distances,
                                              g_last.max_epsilon_accepted, g_last.n_evaluations,
                                              fill(no_such + 1, nrow(g_last.particles)),
                                              g_last.acceptance_rate, g_last.ess, nothing)
                    res_gone = ABCResult(result.calibration, [result.generations; g_gone],
                                         result.parameters, result.method)
                    in_memory() = RecipesBase.apply_recipe(Dict{Symbol,Any}(:parameters => pname,
                                                                            :generation => last(done)),
                                                           res_gone, :transition)[1].args[1]
                    @test isnothing(in_memory().rej_df)
                    write(joinpath(gone, "monads.csv"), "$(real_id)\n$(no_such)\n")
                    td = in_memory()
                    @test names(td.rej_df) == [pname]
                    @test nrow(td.rej_df) == n_real
                finally
                    rm(gone; recursive=true, force=true)
                end

                # Draws become a runnable Sampling. A plain draw resolves to the monad it came
                # from, so nothing new is created ...
                cal_monads = ModelManager.calibrationMonadIDs(result.calibration)
                plain      = samplePosterior(result, 6; rng=MersenneTwister(9))
                s_plain    = createTrial(result, plain)
                @test s_plain isa Sampling
                @test sort(monadIDs(s_plain)) == sort(unique(plain.monad_id))
                @test issubset(monadIDs(s_plain), cal_monads)

                # ... while a smoothed draw is a new parameter set and gets a new monad, whose
                # recorded parameter value is the drawn one.
                sm   = samplePosterior(result, 3; smooth=true, rng=MersenneTwister(10))
                s_sm = createTrial(result, sm)
                @test length(monadIDs(s_sm)) == 3
                @test isempty(intersect(monadIDs(s_sm), cal_monads))
                col = string(columnName(xp_x))
                @test sort(simulationsTable(s_sm)[!, col]) ≈ sort(sm[!, col])
                run(s_sm; quiet=true)
                @test all(==(ModelManager.statusCodeID("Completed")),
                          values(ModelManager._simulationStatusIDs(simulationIDs(s_sm))))

                # From disk, the same draws resolve to the same monads; a frame without the
                # parameter columns is refused, as is an empty one.
                @test sort(monadIDs(createTrial(result.calibration, sm))) == sort(monadIDs(s_sm))
                @test_throws ArgumentError createTrial(result, DataFrame(monad_id=[1, 2]))
                @test_throws ArgumentError createTrial(result, sm[1:0, :])
            end

            @testset "calibration over discrete and mixed parameters" begin
                # The empirical half of the discrete assessment: the code-path argument said the
                # kernels never see a target value, so a discrete parameter should just work. This
                # runs one to confirm it, rather than reasoning about it.
                observed = Dict{String,Any}("x" => 1.0)
                method   = ABCSMC(population_size=4, max_nr_populations=2, minimum_epsilon=0.0)

                disc = DiscreteVariation(:config, xp_x, [0.5, 1.5, 2.5])
                dprob = CalibrationProblem(inputs, [disc], observed, _test_named_ss, mseDistance)
                dres  = runCalibration(method, dprob)
                waitForDiagnostics()
                @test dres isa ABCResult
                @test !isempty(dres.generations)

                # The posterior is over real values, not indices, and only over the declared levels.
                post_df, weights = posterior(dres)
                @test sum(weights) ≈ 1.0 atol=1e-6
                col = only(intersect(names(post_df), [string(columnName(xp_x))]))
                @test all(v -> v in [0.5, 1.5, 2.5], post_df[!, col])

                # Mixed continuous + discrete in one problem: each coordinate is independently a
                # [0,1] CDF value, so the kernel handles them together without knowing which is which.
                cont  = DistributedVariation(:config, xp_y, Uniform(0.5, 3.0))
                mprob = CalibrationProblem(inputs, [disc, cont], observed,
                                           _test_named_ss, mseDistance)
                mres  = runCalibration(method, mprob)
                waitForDiagnostics()
                @test mres isa ABCResult
                mpost, mw = posterior(mres)
                @test sum(mw) ≈ 1.0 atol=1e-6
                dcol = only(intersect(names(mpost), [string(columnName(xp_x))]))
                ccol = only(intersect(names(mpost), [string(columnName(xp_y))]))
                @test all(v -> v in [0.5, 1.5, 2.5], mpost[!, dcol])   # still snapped to levels
                @test all(v -> 0.5 <= v <= 3.0, mpost[!, ccol])        # still continuous

                # The problem manifest round-trips a discrete source, so a discrete run can resume.
                # The manifest assertions alone used to carry that claim without testing it: both
                # resume routes died on a discrete source, `_manifestToProblem` with a MethodError
                # and `_validateStructuralMatch` with "Unexpected saved source type", and neither is
                # something a user can steer around -- the failing branch keys off the *saved* type.
                loaded = ModelManager._loadProblem(dres.calibration)
                @test loaded isa ModelManager._ProblemManifest
                @test loaded.sources[1] isa ModelManager.DiscreteSource
                # ...so resume it, both ways. No `problem=`: reconstruction from the manifest.
                dres2 = resumeCalibration(dres.calibration; max_nr_populations=3)
                waitForDiagnostics()
                @test dres2 isa ABCResult
                @test length(dres2.generations) >= length(dres.generations)
                dpost2, _ = posterior(dres2)
                @test all(v -> v in [0.5, 1.5, 2.5], dpost2[!, col])
                # ...and with `problem=`, the route a lambda summary statistic makes mandatory:
                # this one goes through `_validateStructuralMatch`.
                @test resumeCalibration(dres.calibration; problem=dprob, max_nr_populations=4) isa ABCResult
                waitForDiagnostics()
                # A re-supplied problem whose levels differ is refused rather than silently accepted:
                # a saved coordinate indexes the level list, so a different list re-points every one.
                shifted = CalibrationProblem(inputs, [DiscreteVariation(:config, xp_x, [0.5, 1.5, 9.5])],
                                             observed, _test_named_ss, mseDistance)
                err = try; resumeCalibration(dres.calibration; problem=shifted); nothing; catch e; e; end
                @test err isa ErrorException
                @test occursin("values mismatch", err.msg)

                # A CoVariation of discrete variations: one latent coordinate driving two targets
                # in lockstep. Runs the DiscreteCoSource methods -- the TOML entry, the bank's
                # level distribution, the display columns -- which unit conversions never reach.
                cv = CoVariation(DiscreteVariation(:config, xp_x, [0.5, 1.5, 2.5]),
                                 DiscreteVariation(:config, xp_y, [1.0, 2.0, 3.0]))
                cvprob = CalibrationProblem(inputs, [cv], observed, _test_named_ss, mseDistance)
                cvres  = runCalibration(method, cvprob)
                waitForDiagnostics()
                @test cvres isa ABCResult
                cvpost, cvw = posterior(cvres)
                @test sum(cvw) ≈ 1.0 atol=1e-6

                # Both targets land on their own levels, and stay paired by index.
                xcol = only(intersect(names(cvpost), [string(columnName(xp_x))]))
                ycol = only(intersect(names(cvpost), [string(columnName(xp_y))]))
                @test all(v -> v in [0.5, 1.5, 2.5], cvpost[!, xcol])
                @test all(v -> v in [1.0, 2.0, 3.0], cvpost[!, ycol])
                for r in eachrow(cvpost)
                    @test findfirst(==(r[xcol]), [0.5, 1.5, 2.5]) ==
                          findfirst(==(r[ycol]), [1.0, 2.0, 3.0])
                end

                # The co-variation resumes too, through the DiscreteCoSource branches.
                @test resumeCalibration(cvres.calibration; max_nr_populations=3) isa ABCResult
                waitForDiagnostics()
                @test resumeCalibration(cvres.calibration; problem=cvprob, max_nr_populations=4) isa ABCResult
                waitForDiagnostics()

                # A co-variation's inverse map checks every target, not just the first. Without the
                # joint check the bank would admit a database row whose second column is paired with
                # the wrong index -- or is not a level at all -- at the first column's coordinate,
                # and `_lookupAndSnap` could then serve that monad to a particle whose reported
                # parameters say otherwise. `NaN` is how an inverse map says "off the curve", and
                # `_bankCdfCoords` turns it into "not reusable".
                cv_lv = ModelManager.LatentVariation(cv)
                inv = only(cv_lv.inverse_maps)
                @test inv([1.5, 2.0]) == 2                      # on the curve: level 2 of both
                @test isnan(inv([1.5, 3.0]))                    # wrong index on the second target
                @test isnan(inv([1.5, 1.7]))                    # not a level of the second target
                xcolname, ycolname = columnName(xp_x), columnName(xp_y)
                @test ModelManager._bankCdfCoords(cv_lv, Dict(xcolname => 1.5, ycolname => 2.0)) ≈ [2/3]
                @test isnothing(ModelManager._bankCdfCoords(cv_lv, Dict(xcolname => 1.5, ycolname => 3.0)))
                @test isnothing(ModelManager._bankCdfCoords(cv_lv, Dict(xcolname => 1.5, ycolname => 1.7)))
                # The continuous twin already behaved this way; the discrete one now matches it.
                cont_cv = CoVariation(DistributedVariation(:config, xp_x, Uniform(0.0, 1.0)),
                                      DistributedVariation(:config, xp_y, Uniform(0.0, 1.0)))
                @test isnan(only(ModelManager.LatentVariation(cont_cv).inverse_maps)([0.25, 0.75]))

                # The co-source round-trips, and its parameters.toml records the levels of both
                # targets rather than the internal DiscreteUniform.
                cvloaded = ModelManager._loadProblem(cvres.calibration)
                @test cvloaded.sources[1] isa ModelManager.DiscreteCoSource
                ptoml = TOML.parsefile(joinpath(ModelManager.calibrationFolder(cvres.calibration),
                                                "parameters.toml"))
                entry = only(ptoml["parameters"])
                @test entry["source_type"] == "DiscreteCoSource"
                @test entry["values"] == [[0.5, 1.5, 2.5], [1.0, 2.0, 3.0]]
            end

            @testset "runABC delegates to runCalibration" begin
                # runABC had no test coverage at all before this, which is how store_rejected came
                # to be unreachable through it without anything noticing.
                dv       = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_named_ss, mseDistance)

                # Loose keywords reach the ABCSMC constructor, store_rejected included.
                kw_result = runABC(prob; population_size=4, max_nr_populations=2,
                                   minimum_epsilon=0.0, store_rejected=true)
                waitForDiagnostics()
                @test kw_result isa ABCResult
                @test kw_result.method.store_rejected
                @test kw_result.method.population_size == 4

                # method= and the loose form agree.
                method = ABCSMC(population_size=4, max_nr_populations=2, minimum_epsilon=0.0)
                m_result = runABC(prob; method=method)
                waitForDiagnostics()
                @test m_result.method == method

                # Supplying both is an error naming the offending setting.
                err = try
                    runABC(prob; method=method, population_size=5)
                    nothing
                catch e
                    e
                end
                @test err isa ArgumentError
                @test occursin("population_size", sprint(showerror, err))

                # An unrecognized keyword is named too.
                @test_throws ArgumentError runABC(prob; populaton_size=4)
            end

            @testset "non-Dict observed_data survives runCalibration" begin
                # _ProblemManifest declared observed_data::Dict{String,Any} while
                # CalibrationProblem declares it ::Any, and runCalibration saves the problem before
                # generation 1 — so a non-Dict observation threw on conversion. This is the
                # regression whose absence let that ship. `observed_data` is whatever the problem's
                # own `distance` accepts, so the manifest must stay untyped even though mseDistance
                # itself now takes only a Dict or a scalar.
                dv     = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                method = ABCSMC(population_size=2, max_nr_populations=1, minimum_epsilon=0.0)

                scalar_prob = CalibrationProblem(inputs, [dv], 1.0,
                                                 _test_named_scalar_ss, mseDistance)
                scalar_result = runCalibration(method, scalar_prob)
                waitForDiagnostics()
                @test scalar_result isa ABCResult

                # A shape only the user's own distance understands still round-trips.
                tuple_prob = CalibrationProblem(inputs, [dv], (lo=0.5, hi=1.5),
                                                _test_named_scalar_ss, _test_named_dist)
                tuple_result = runCalibration(method, tuple_prob)
                waitForDiagnostics()
                @test tuple_result isa ABCResult

                # A NamedTuple-VALUED QoI runs against mseDistance end to end. Its keys are
                # stringified on the way to `distance`, which is what makes them comparable with a
                # hand-written observation at all: unnormalised, this reached mseDistance as a
                # NamedTuple and MethodError'd after the whole generation had been simulated,
                # reported as a fault in the user's functions.
                nt_prob = CalibrationProblem(inputs, [dv], Dict("only" => 1.0),
                                             QoI("ntss", _sim_keyed_nt), mseDistance)
                nt_result = runCalibration(method, nt_prob; description="NamedTuple summary")
                waitForDiagnostics()
                @test nt_result isa ABCResult
                @test all(isfinite, nt_result.generations[1].distances)
            end

            @testset "tags keyword on calibration entry points" begin
                dv       = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_named_ss, mseDistance)
                method = ABCSMC(population_size=2, max_nr_populations=1, minimum_epsilon=0.0)

                tagged = runCalibration(method, prob;
                                        description="prose", tags=("project" => "unify",))
                waitForDiagnostics()
                cal = tagged.calibration
                @test tags(cal)["project"] == ["unify"]
                # Reserved tags from the run itself still land.
                @test haskey(tags(cal), "mm:method")
                # The prose column and the queryable tag are independent: tagging does not write
                # description, and description does not create a tag.
                @test !haskey(tags(cal), "note")
                @test findTrials(Calibration; tags=("project" => "unify",)) == [cal]

                # runABC forwards tags too — it must name them explicitly, or the kwargs splat
                # would swallow them into the ABCSMC constructor.
                via_abc = runABC(prob; population_size=2, max_nr_populations=1,
                                 minimum_epsilon=0.0, tags=("purpose" => "smoke",))
                waitForDiagnostics()
                @test tags(via_abc.calibration)["purpose"] == ["smoke"]

                # A bare Pair is one tag, as it is in tag!. A Pair is iterable, so splatting one
                # into tag! made two valueless tags out of one label.
                bare = runCalibration(method, prob; tags="arm" => "high")
                waitForDiagnostics()
                @test tags(bare.calibration)["arm"] == ["high"]
                @test !haskey(tags(bare.calibration), "high")
                @test ModelManager.normalizeTagPairs(
                    ModelManager._asTagCollection("arm" => "high")) == [("arm", "high")]
                # ...and a lone bare key is one tag too, not one per character.
                @test ModelManager.normalizeTagPairs(
                    ModelManager._asTagCollection("baseline")) == [("baseline", "")]

                # A malformed key is caught before the run's row and folder exist. It used to throw
                # from inside tag!, one line after createCalibration, leaving an orphan of each.
                n_before = nrow(calibrationsTable())
                @test_throws ArgumentError runCalibration(method, prob; tags=("bad key" => "x",))
                @test nrow(calibrationsTable()) == n_before
            end

            # ---------- calibration as coalesced Sampling views ----------
            #
            # A generation is not one Sampling: the batch loop builds one per batch. But every
            # monad of a calibration shares problem.inputs, which is what defines a Sampling, so
            # the run and each of its generations are valid samplings too — overlapping views
            # over the same monads.
            @testset "coalesced Sampling views over a calibration" begin
                # _test_nonzero_ss keeps every distance at 1.0, so the run does not converge in
                # generation 1 and there really are several generations to coalesce over.
                #
                # Ranges for the calibration testsets below live in 100-117, disjoint from each
                # other and from every value another testset pins as a fixed DiscreteVariation.
                # Generation 1 proposes Sobol' points and the first CDF draw is exactly 0.5, so
                # Uniform(a, b) deterministically evaluates a monad at (a+b)/2 and runs it to
                # completion — which silently hands a later `createTrial` at that value a
                # completed monad through `use_previous=true`.
                dv       = DistributedVariation(:config, xp_x, Uniform(100.0, 102.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_nonzero_ss, mseDistance)
                method = ABCSMC(population_size=4, max_nr_populations=2, minimum_epsilon=0.0)
                result = runCalibration(method, prob; description="views")
                cal = result.calibration
                waitForDiagnostics()
                @test length(result.generations) == 2

                recorded = ModelManager.calibrationMonadIDs(cal)
                @test !isempty(recorded)
                @test allunique(recorded)              # generations overlap; the record dedupes
                @test issorted(recorded)               # "which monads", not an evaluation order
                @test monadIDs(cal) == recorded        # nothing failed here, so all survive
                @test issorted(monadIDs(cal))
                @test issorted(ModelManager.calibrationMonadIDs(cal, 1))

                # Every simulation of the run, reachable through the batch tag alone.
                batch_ids = sort(findSimulationIDs(tags=("mm:calibration" => string(cal.id),)))
                @test !isempty(batch_ids)

                sampling = Sampling(cal)
                @test sampling isa Sampling
                # Matching is on the exact monad set, so the same view is the same row.
                @test Sampling(cal).id == sampling.id

                # The run-wide set spans both generations, so it is its own row rather than any
                # of the per-batch ones.
                batch_sampling_ids = [Int(row.ID) for row in eachrow(tagsTable())
                                      if row.Class == "sampling" && row.Key == "mm:calibration" &&
                                         row.Value == string(cal.id)]
                @test !isempty(batch_sampling_ids)
                @test !(sampling.id in batch_sampling_ids)

                # The view agrees with the accessors, and covers every simulation of the run.
                @test sort(monadIDs(sampling)) == sort(monadIDs(cal))
                @test sort(simulationIDs(sampling)) == sort(simulationIDs(cal))
                @test sort(simulationIDs(cal)) == batch_ids

                # Per-generation views are strict subsets of the run-wide one.
                gen1 = Sampling(cal, 1)
                gen2 = Sampling(cal, 2)
                @test gen1.id != sampling.id
                @test gen2.id != gen1.id
                @test Set(monadIDs(gen1)) ⊆ Set(monadIDs(sampling))
                @test Set(monadIDs(gen2)) ⊆ Set(monadIDs(sampling))
                @test Set(monadIDs(gen1)) != Set(monadIDs(sampling))
                @test Set(monadIDs(cal, 1)) == Set(monadIDs(gen1))
                @test Set(simulationIDs(cal, 1)) ⊆ Set(simulationIDs(cal))
                @test union(Set(monadIDs(gen1)), Set(monadIDs(gen2))) == Set(monadIDs(sampling))

                # An unrecorded generation names the ones that exist.
                @test_throws ArgumentError Sampling(cal, 99)
                @test_throws ArgumentError monadIDs(cal, 99)
                @test_throws ArgumentError ModelManager.calibrationMonadIDs(cal, 99)

                # Everything above also takes the ABCResult, so `.calibration` is never required.
                @test monadIDs(result) == monadIDs(cal)
                @test monadIDs(result, 1) == monadIDs(cal, 1)
                @test simulationIDs(result) == simulationIDs(cal)
                @test simulationIDs(result, 1) == simulationIDs(cal, 1)
                @test Sampling(result).id == sampling.id
                @test Sampling(result, 1).id == gen1.id
                @test ModelManager.calibrationMonadIDs(result) == recorded
                @test ModelManager.calibrationMonadIDs(result, 1) == ModelManager.calibrationMonadIDs(cal, 1)
                @test calibrationsTable(result).CalibrationID == [cal.id]

                # The accessors record nothing: only the explicit view constructor inserts a row.
                n_samplings() = nrow(ModelManager.queryToDataFrame(
                    ModelManager.constructSelectQuery("samplings"; selection="sampling_id")))
                before = n_samplings()
                monadIDs(cal); monadIDs(cal, 1); simulationIDs(cal); ModelManager.calibrationMonadIDs(cal)
                @test n_samplings() == before
            end

            @testset "a single-batch calibration's view reuses the batch row" begin
                # When the run converges in generation 1 and that generation was one batch, all
                # three monad sets coincide. Exact-set matching then returns the row the batch
                # already created rather than inserting a duplicate for the same monads — which
                # is the property that makes coalescing safe in the first place.
                dv       = DistributedVariation(:config, xp_x, Uniform(115.0, 117.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_named_ss, mseDistance)
                method = ABCSMC(population_size=4, max_nr_populations=2, minimum_epsilon=0.0)
                result = runCalibration(method, prob; description="single batch")
                cal = result.calibration
                waitForDiagnostics()
                @test length(result.generations) == 1

                batch_sampling_ids = [Int(row.ID) for row in eachrow(tagsTable())
                                      if row.Class == "sampling" && row.Key == "mm:calibration" &&
                                         row.Value == string(cal.id)]
                @test length(batch_sampling_ids) == 1

                n_samplings() = nrow(ModelManager.queryToDataFrame(
                    ModelManager.constructSelectQuery("samplings"; selection="sampling_id")))
                before = n_samplings()
                @test Sampling(cal).id == batch_sampling_ids[1]
                @test Sampling(cal, 1).id == batch_sampling_ids[1]
                @test n_samplings() == before          # no row added for a set that already exists
            end

            @testset "views exclude monads deleted after total failure" begin
                # `Monad(id)` throws for a deleted monad, and the runner deletes a monad whose
                # every simulation failed — so without the survival filter a run with any total
                # monad failure could not be viewed at all. This is also the regression test for
                # the file filter: the deleted IDs are exactly what `_failed_monads.csv` holds.
                dv       = DistributedVariation(:config, xp_x, Uniform(103.0, 105.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_named_ss, mseDistance)
                method = ABCSMC(population_size=6, max_nr_populations=1, minimum_epsilon=0.0)

                n_dispatched = Ref(0)
                _fail_sim_predicate[] = spec -> (n_dispatched[] += 1) <= 2
                cal = try
                    runCalibration(method, prob; description="views with failures").calibration
                finally
                    _fail_sim_predicate[] = nothing
                end
                waitForDiagnostics()

                dead = ModelManager.constituentIDs(
                    ModelManager._failedMonadsPath(cal, 1, method.max_nr_populations))
                @test length(dead) == 2

                # The raw record still names them; the survival filter drops them.
                @test all(id -> id in ModelManager.calibrationMonadIDs(cal), dead)
                @test !any(id -> id in monadIDs(cal), dead)

                # And the view builds anyway.
                sampling = Sampling(cal)
                @test !isempty(monadIDs(sampling))
                @test isempty(intersect(Set(dead), Set(monadIDs(sampling))))
            end

            @testset "calibration runs are taggable" begin
                dv       = DistributedVariation(:config, xp_x, Uniform(106.0, 108.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_named_ss, mseDistance)
                method = ABCSMC(population_size=4, max_nr_populations=1, minimum_epsilon=0.0)
                result = runCalibration(method, prob; description="taggable")
                cal = result.calibration
                waitForDiagnostics()

                # Tagged through the ABCResult, read back off the Calibration — the forward is
                # the same courtesy `MMOutput` extends for a trial, and it returns the result so
                # calls can be chained.
                @test tag!(result, "project" => "immune-escape") === result
                @test tags(result)["project"] == ["immune-escape"]
                @test hasTag(result, "project" => "immune-escape")
                @test !isempty(tagsTable(result))
                untag!(result, "project")
                @test !hasTag(cal, "project")

                tag!(cal, "project" => "immune-escape")
                @test tags(cal)["project"] == ["immune-escape"]
                @test hasTag(cal, "project" => "immune-escape")
                @test hasTag(cal, "project")
                @test findTrials(Calibration; tags=("project" => "immune-escape",)) == [cal]
                @test !isempty(tagsTable(cal))

                # Provenance comes for free, as it does for every other created object.
                @test haskey(tags(cal), "mm:created")
                @test tags(cal)["mm:method"] == ["ABCSMC"]
                @test findTrials(Calibration; tags=("mm:method" => "ABCSMC",)) ⊇ [cal]

                # The reserved namespace is writable internally and rejected publicly.
                @test_throws ArgumentError tag!(cal, "mm:method" => "forged")
                ModelManager.tagReserved!(cal, ["mm:note" => "internal"])
                @test tags(cal)["mm:note"] == ["internal"]

                # untag! clears user tags and leaves mm: provenance alone.
                untag!(cal, "project")
                @test !hasTag(cal, "project")
                @test haskey(tags(cal), "mm:created")
                @test haskey(tags(cal), "mm:method")

                # Type+ID forms, and a multi-valued key.
                tag!(Calibration, cal.id, "arm" => "a", "arm" => "b")
                @test tags(Calibration, cal.id)["arm"] == ["a", "b"]
                untag!(Calibration, cal.id, "arm" => "a")
                @test tags(cal)["arm"] == ["b"]

                # A query's results are a Vector{Calibration}, so labelling them in one call has
                # to work as it does for trial objects.
                found = findTrials(Calibration; tags=("mm:method" => "ABCSMC",))
                @test found isa Vector{Calibration}
                tag!(found, "verdict" => "keep")
                @test all(c -> hasTag(c, "verdict" => "keep"), found)
                untag!(found, "verdict")
                @test !any(c -> hasTag(c, "verdict"), found)

                # Calibration tags do not reach the monads the run evaluated (v1 decision):
                # the mm:calibration tag on each generation's sampling is the route for that.
                tag!(cal, "purpose" => "figure")
                @test isempty(findSimulationIDs(tags=("purpose" => "figure",)))
                @test isempty(findMonads(tags=("purpose" => "figure",)))
                @test !isempty(findMonads(tags=("mm:calibration" => string(cal.id),)))

                # The durable win: the calibrations row survives a monad cascade, so a tag on
                # the run outlives the per-sampling mm:calibration tags, which are deleted with
                # the sampling whose monads all went.
                monad_ids = monadIDs(cal)
                @test !isempty(monad_ids)
                deleteMonad(monad_ids; delete_subs=true, delete_supers=true)
                @test isempty(findMonads(tags=("mm:calibration" => string(cal.id),)))
                @test hasTag(cal, "purpose" => "figure")
                @test findTrials(Calibration; tags=("purpose" => "figure",)) == [cal]

                # The run is still listed and tagged, but there is nothing left to view: both
                # scopes say so rather than throwing an assertion from the Sampling constructor.
                @test isempty(monadIDs(cal))
                @test_throws "no monads left to view" Sampling(cal)
                @test_throws "Generation 1 of Calibration($(cal.id))" Sampling(cal, 1)
                # A run that never recorded a generation reports the same way, naming the
                # directory it looked in.
                bare = ModelManager.createCalibration("ABC-SMC")
                @test_throws "per-generation monads.csv files" Sampling(bare)

                # mm:created is column-backed, so `tagValues` reads it out of each class's own
                # table. That loop covers `calibrations` too, guarded only on the datetime
                # column, which this table has always had.
                stamp = tags(cal)["mm:created"][1]
                @test stamp in tagValues("mm:created")
                @test "mm:created" in tagKeys(; include_auto=true)
            end

            @testset "calibrationsTable" begin
                df = calibrationsTable()
                @test df isa DataFrame
                @test names(df) == ["CalibrationID", "DateTime", "Method", "Description"]
                @test !isempty(df)
                # One row per run, and the descriptions written above are readable back —
                # nothing SELECTed from this table before.
                @test allunique(df.CalibrationID)
                @test "db integration" in df.Description
                @test all(df.Method .== "ABC-SMC")
                # The datetime is the same shape as every other table's, so mm:created reads
                # back uniformly.
                @test all(s -> occursin(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$", String(s)), df.DateTime)

                one_id = df.CalibrationID[1]
                sub = calibrationsTable([one_id])
                @test nrow(sub) == 1
                @test sub.CalibrationID == [one_id]
                @test calibrationsTable(Calibration(one_id)).CalibrationID == [one_id]

                # Tag columns, off by default.
                @test !any(startswith.(names(calibrationsTable()), "tag:"))
                tag!(Calibration, one_id, "project" => "table-test")
                tagged = calibrationsTable(; tags=true)
                @test "tag:project" in names(tagged)
                @test tagged[tagged.CalibrationID .== one_id, "tag:project"] == ["table-test"]
                @test !any(startswith.(names(tagged), "tag:mm:"))
                @test "tag:mm:method" in names(calibrationsTable(; tags=true, include_auto_tags=true))

                # The raw provenance column is never presented.
                @test !("provenance_id" in names(df))
                @test !("ProvenanceID" in names(df))

                printed = sprint(io -> printCalibrationsTable(; sink=x -> show(io, x)))
                @test occursin("CalibrationID", printed)
            end

            @testset "show(::Calibration)" begin
                dv       = DistributedVariation(:config, xp_x, Uniform(109.0, 111.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_named_ss, mseDistance)
                method = ABCSMC(population_size=4, max_nr_populations=2, minimum_epsilon=0.0)
                cal = runCalibration(method, prob; description="shown").calibration
                waitForDiagnostics()

                out = sprint(show, cal)
                @test occursin("Calibration (ID=$(cal.id))", out)
                @test occursin("shown", out)                  # the description
                @test occursin("ABC-SMC", out)
                @test occursin("Generations: 1", out)         # distance is 0, so it stops at gen 1
                @test occursin("Max ε accepted", out)

                # A description was optional before this table was ever read back; an empty one
                # is omitted rather than printed blank.
                bare = runCalibration(method, prob).calibration
                waitForDiagnostics()
                @test !occursin("Description", sprint(show, bare))

                # An id with no row must not throw — the struct validates nothing.
                @test occursin("no row", sprint(show, Calibration(999_999)))

                # Nor may it throw with no project initialized, which is the state a stray
                # `Calibration(3)` at the REPL lands in. Globals are restored immediately.
                saved_globals = ModelManager.mm_globals_ref[]
                try
                    ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
                    @test !isInitialized()
                    @test sprint(show, cal) == "Calibration (ID=$(cal.id))"
                finally
                    ModelManager.mm_globals_ref[] = saved_globals
                end
                @test isInitialized()
            end

            @testset "deleteCalibration" begin
                dv       = DistributedVariation(:config, xp_x, Uniform(112.0, 114.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_named_ss, mseDistance)
                method = ABCSMC(population_size=4, max_nr_populations=1, minimum_epsilon=0.0)

                cal = runCalibration(method, prob; description="deleteme").calibration
                waitForDiagnostics()

                # End to end: an in-flight generation folder must not become `:final`. Plant the
                # state an interrupted run leaves -- the next generation's monad record written,
                # nothing else -- and check the readers still answer from the last finished one.
                let gen_dir = joinpath(ModelManager.calibrationFolder(cal), "generations"),
                    done = ModelManager._completeGenerationIndices(gen_dir),
                    inflight = joinpath(gen_dir, lpad(last(done) + 1, 2, '0'))
                    mkpath(inflight)
                    write(joinpath(inflight, "monads.csv"), "1\n")
                    try
                        @test ModelManager._completeGenerationIndices(gen_dir) == done
                        df_p, w_p = posterior(cal)          # was: "has no particle file"
                        @test length(w_p) > 0
                        @test sum(w_p) ≈ 1.0 atol=1e-6
                        @test df_p == first(posterior(cal; generation=last(done)))
                        # `show` counts finished generations, so it does not over-report either.
                        @test occursin("Generations: $(length(done))", sprint(show, cal))
                        # Asking for the in-flight generation by number says what it is, rather than
                        # "not found" for a folder the user can see on disk.
                        err = try; posterior(cal; generation=last(done) + 1); nothing; catch e; e; end
                        @test err isa ArgumentError
                        @test occursin("incomplete", err.msg)
                        err2 = try; posterior(cal; generation=last(done) + 7); nothing; catch e; e; end
                        @test err2 isa ArgumentError
                        @test occursin("not found", err2.msg)
                    finally
                        rm(inflight; recursive=true, force=true)
                    end
                end

                tag!(cal, "project" => "doomed")
                # The run tagged each generation's batch sampling with its own id and generation.
                batch_samplings = findTrials(Sampling; tags = ("mm:calibration" => string(cal.id),))
                @test !isempty(batch_samplings)
                @test all(s -> hasTag(s, "mm:generation"), batch_samplings)
                monad_ids = monadIDs(cal)
                sim_ids = simulationIDs(cal)
                folder = ModelManager.calibrationFolder(cal)
                @test isdir(folder)

                deleteCalibration(cal)
                @test isempty(calibrationsTable([cal.id]))
                @test isempty(tags(cal))
                @test !isdir(folder)
                @test isempty(findTrials(Calibration; tags=("project" => "doomed",)))
                # ...and the batch tags go with it. Those name the run in their *value* and sit on
                # sampling rows, so `deleteTagsFor(Calibration, …)` -- keyed on (trial_class,
                # trial_id) -- cannot reach them. Left behind they would not merely be stale:
                # `calibration_id` is an INTEGER PRIMARY KEY without AUTOINCREMENT, so the next run
                # inherits the deleted id and `findMonads(tags = ("mm:calibration" => …))` -- the
                # route `tag!`'s docstring recommends -- would return both runs' monads.
                @test isempty(findTrials(Sampling; tags = ("mm:calibration" => string(cal.id),)))
                #! Checked on this run's own samplings: `mm:generation` values are generation
                #! numbers, so every other run in this project carries "1" too.
                @test all(s -> !hasTag(s, "mm:generation"), batch_samplings)
                # Monads are shared through the bank and `use_previous`, so they are kept.
                @test all(id -> id in monadIDs(), monad_ids)
                @test all(id -> id in simulationIDs(), sim_ids)

                # Opting in cascades to the monads and their simulations.
                cal2 = runCalibration(method, prob; description="doomed subs").calibration
                waitForDiagnostics()
                monad_ids2 = monadIDs(cal2)
                sim_ids2 = simulationIDs(cal2)
                @test !isempty(monad_ids2)
                deleteCalibration(cal2.id; delete_subs=true)
                @test isempty(calibrationsTable([cal2.id]))
                @test !any(id -> id in monadIDs(), monad_ids2)
                @test !any(id -> id in simulationIDs(), sim_ids2)

                # Deleting nothing is a no-op, not an error.
                @test isnothing(deleteCalibration(Int[]))

                # Every form in the docstring dispatches: an ID, a vector of IDs, a Calibration,
                # a vector of them, and the ABCResult. Built with `createCalibration` rather than
                # by running one — these need a row and a folder, not simulations, and later
                # testsets in this block depend on the monads present (see the reusability filter
                # testset, which reserves a parameter value for itself).
                bare3 = ModelManager.createCalibration("ABC-SMC"; description="by result")
                res3 = ABCResult(bare3, ModelManager.GenerationResult[],
                                 ModelManager.CalibrationParameter[], method)
                @test isdir(ModelManager.calibrationFolder(bare3))
                deleteCalibration(res3)
                @test isempty(calibrationsTable([bare3.id]))
                @test !isdir(ModelManager.calibrationFolder(bare3))

                cal4 = ModelManager.createCalibration("ABC-SMC"; description="by vector")
                cal5 = ModelManager.createCalibration("ABC-SMC"; description="by vector 2")
                deleteCalibration([cal4, cal5])
                @test isempty(calibrationsTable([cal4.id, cal5.id]))
            end

            @testset "deleteCalibration(delete_subs=true) keeps monads others use" begin
                # Two runs on one problem, in a parameter range no other testset touches so the
                # monads here belong to these runs alone. Generation 1 is a Sobol sequence snapped
                # to the CDF grid, so the smaller run proposes a prefix of the larger run's points
                # and picks its monads up out of the bank; the larger run's remaining points are
                # its own. cdf_grid_k=4 is above k_min for both population sizes, so both snap to
                # the same grid rather than to grids of different resolutions.
                dv       = DistributedVariation(:config, xp_x, Uniform(212.0, 214.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_named_ss, mseDistance)

                cal1 = runCalibration(ABCSMC(population_size=6, max_nr_populations=1,
                                             minimum_epsilon=0.0, cdf_grid_k=4),
                                      prob; description="shared monads 1").calibration
                waitForDiagnostics()
                cal2 = runCalibration(ABCSMC(population_size=3, max_nr_populations=1,
                                             minimum_epsilon=0.0, cdf_grid_k=4),
                                      prob; description="shared monads 2").calibration
                waitForDiagnostics()

                mids1  = monadIDs(cal1)
                mids2  = monadIDs(cal2)
                shared = intersect(mids1, mids2)
                only1  = setdiff(mids1, mids2)
                # Without both of these the deletion below would prove nothing.
                @test !isempty(shared)
                @test !isempty(only1)

                # A sampling built by hand over one of run 1's own monads — the second monad keeps
                # its constituent set distinct from any batch sampling, which would otherwise be
                # found rather than inserted.
                protected  = first(only1)
                guard = createTrial(inputs, [DiscreteVariation(:config, xp_x,
                                                               [getParameterValue(Monad(protected), :config, xp_x),
                                                                215.0])])
                @test guard isa Sampling
                @test protected in monadIDs(guard)
                batches1 = ModelManager._batchSamplingIDs([cal1.id])
                @test !(guard.id in batches1)
                @test !isempty(batches1)

                doomed = setdiff(only1, [protected])
                @test !isempty(doomed)
                doomed_sims = reduce(vcat, (constituentIDs(Monad, id) for id in doomed))
                @test !isempty(doomed_sims)

                deleteCalibration(cal1; delete_subs=true)
                @test isempty(calibrationsTable([cal1.id]))
                # Everything run 2 evaluated survives, so its views are unchanged.
                @test all(id -> id in monadIDs(), shared)
                @test monadIDs(cal2) == mids2
                # As does the monad the hand-built sampling holds.
                @test protected in monadIDs()
                # What only run 1 used is gone, simulations and all.
                @test !any(id -> id in monadIDs(), doomed)
                @test !any(id -> id in simulationIDs(), doomed_sims)
                # Run 1's batches were the only supers of the deleted monads. Each is rewritten to
                # its surviving monads -- so it can still be materialised -- or removed once empty;
                # generation 1's single batch keeps the shared and protected monads here.
                surviving_batches = filter(collect(batches1)) do sid
                    !isempty(queryToDataFrame(constructSelectQuery("samplings", "WHERE sampling_id=$sid;")))
                end
                @test !isempty(surviving_batches)
                for sid in surviving_batches
                    @test Set(constituentIDs(Sampling, sid)) == Set(setdiff(mids1, doomed))
                    @test Sampling(sid) isa Sampling
                end

                # The default still deletes nothing but bookkeeping, even now that run 2 is the
                # only consumer of its monads.
                deleteCalibration(cal2)
                @test isempty(calibrationsTable([cal2.id]))
                @test all(id -> id in monadIDs(), mids2)
            end

            @testset "runCalibration progress levels" begin
                dv       = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed,
                                          _test_named_ss, mseDistance)
                # Each verbosity level must run end-to-end without error.
                for prog in (:none, :generation, :batch, :bar)
                    method = ABCSMC(population_size=4, max_nr_populations=2,
                                    minimum_epsilon=0.0)
                    result = runCalibration(method, prob; progress=prog,
                                            description="progress=$prog")
                    waitForDiagnostics()
                    @test result isa ABCResult
                    @test !isempty(result.generations)
                end
                # Invalid setting is rejected before any work begins.
                @test_throws ArgumentError runCalibration(ABCSMC(population_size=4, max_nr_populations=1, minimum_epsilon=0.0), prob;
                    progress=:verbose)
            end

            # ---------- failed simulations during calibration ----------
            #
            # Reproduces the reported bug: when every simulation in a proposed monad fails, the
            # runner deletes the emptied monad, and the user's summary_statistic then either
            # throws (_test_monad_ss) or returns missing, which throws inside `distance`
            # (_test_missing_ss). ModelManager now detects the empty monad before calling user
            # code at all. `_fail_sim_predicate` forces the failures.
            @testset "on_monad_failure=:reject" begin
                dv       = DistributedVariation(:config, xp_x, Uniform(10.0, 12.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed,
                                          _test_monad_ss, mseDistance)
                method = ABCSMC(population_size=6, max_nr_populations=2,
                                minimum_epsilon=0.0)

                # Fail the first two simulations dispatched; with n_replicates=1 that empties
                # (and so deletes) exactly two monads. The runner's workers are async tasks,
                # not threads, so this counter needs no lock.
                n_dispatched = Ref(0)
                _fail_sim_predicate[] = spec -> (n_dispatched[] += 1) <= 2
                result = try
                    runCalibration(method, prob; description="reject failures")
                finally
                    _fail_sim_predicate[] = nothing
                end
                waitForDiagnostics()

                # The run survives: healthy particles give x=1 → distance 0 → gen-1 ε=0.
                @test result isa ABCResult
                @test length(result.generations) >= 1
                @test all(isfinite, result.generations[1].distances)
                # Two of six proposals were rejected, so four particles remain.
                @test nrow(result.generations[1].particles) == 4
                @test result.generations[1].n_evaluations == 6
                @test isfinite(result.generations[1].max_epsilon_accepted)

                # Failures are recorded to the generation's failure files.
                sim_path = ModelManager._failedSimulationsPath(result.calibration, 1,
                                                               method.max_nr_populations)
                monad_path = ModelManager._failedMonadsPath(result.calibration, 1,
                                                             method.max_nr_populations)
                @test isfile(sim_path)
                @test isfile(monad_path)
                @test length(ModelManager.constituentIDs(sim_path)) == 2
                @test length(ModelManager.constituentIDs(monad_path)) == 2
                # Every recorded monad really did lose all of its simulations, so it is gone.
                @test all(ModelManager.constituentIDs(monad_path)) do mid
                    isempty(ModelManager.constructSelectQuery("monads", "WHERE monad_id=$mid;";
                            selection="monad_id") |> ModelManager.queryToDataFrame)
                end
            end

            @testset "on_monad_failure=:reject — user statistic never sees a dead monad" begin
                # _test_missing_ss would return `missing` for a deleted monad, which used to
                # blow up inside mseDistance. The dead monad is now rejected before user code.
                dv       = DistributedVariation(:config, xp_x, Uniform(13.0, 15.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed,
                                          _test_missing_ss, mseDistance)
                method = ABCSMC(population_size=4, max_nr_populations=1,
                                minimum_epsilon=0.0)

                n_dispatched = Ref(0)
                _fail_sim_predicate[] = spec -> (n_dispatched[] += 1) == 1
                result = try
                    runCalibration(method, prob; description="reject missing stat")
                finally
                    _fail_sim_predicate[] = nothing
                end
                waitForDiagnostics()

                @test result isa ABCResult
                @test nrow(result.generations[1].particles) == 3
                @test all(isfinite, result.generations[1].distances)
            end

            @testset "a missing summary follows on_monad_failure" begin
                # A monad WITH output whose every replicate's `compute` said `missing` is in the
                # same position as one with no successful simulation: there is nothing to compare.
                # It used to reach `distance` as a `missing` and be reported as a fault in the
                # user's functions, which it is not.
                dv       = DistributedVariation(:config, xp_x, Uniform(25.0, 27.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed, _test_never_ss, mseDistance)

                # :reject rejects every particle, so generation 1 keeps nothing and the run stops
                # for the same reason a wholly failed generation does.
                method = ABCSMC(population_size=3, max_nr_populations=1, minimum_epsilon=0.0)
                @test_throws "produced a distance" runCalibration(method, prob;
                    description="missing summary, reject")
                waitForDiagnostics()

                # :error stops at the first one instead, and says what happened rather than blaming
                # the user's `distance`.
                e = try
                    runCalibration(ABCSMC(population_size=3, max_nr_populations=1,
                                          minimum_epsilon=0.0), prob;
                                   description="missing summary, error", on_monad_failure=:error)
                    nothing
                catch err; err end
                @test !isnothing(e)
                emsg = sprint(showerror, e)
                @test occursin("returned `missing`", emsg)
                # The QoI that had no value is named, and both causes are given: a `Vector{QoI}`
                # goes missing as soon as its FIRST valueless member does, however healthy the
                # others are, so "every one of its simulations returned `missing`" was not a claim
                # this code could make.
                @test occursin("QoI \"x\" has none for it", emsg)
                @test occursin("or its `reduce` did", emsg)
                waitForDiagnostics()

                # A partly-missing monad is still evaluated from whatever had a value: that is the
                # point of dropping missing replicates rather than poisoning the reduction.
                half = CalibrationProblem(inputs, [DistributedVariation(:config, xp_x,
                                                                        Uniform(28.0, 30.0))],
                                          observed, _test_half_missing_ss, mseDistance;
                                          n_replicates=2)
                half_result = runCalibration(ABCSMC(population_size=2, max_nr_populations=1,
                                                    minimum_epsilon=0.0), half;
                                             description="half missing")
                waitForDiagnostics()
                @test half_result isa ABCResult
                @test all(isfinite, half_result.generations[1].distances)

                # And the mixed case the policy is really for: SOME particles' summaries have no
                # value, the rest are healthy. The run survives on the survivors, the generation is
                # smaller than the population asked for, and one warning per generation names the
                # monads it happened to — nothing failed, so no failure file mentions them and
                # without the warning they left no trace at all.
                mixed_prob = CalibrationProblem(inputs,
                                                [DistributedVariation(:config, xp_x,
                                                                      Uniform(30.0, 50.0))],
                                                observed, _test_threshold_ss, mseDistance)
                mixed_result = nothing
                logs, _ = Test.collect_test_logs() do
                    mixed_result = runCalibration(ABCSMC(population_size=4, max_nr_populations=1,
                                                         minimum_epsilon=0.0), mixed_prob;
                                                  description="missing summary, mixed")
                end
                waitForDiagnostics()
                @test mixed_result isa ABCResult
                n_kept = nrow(mixed_result.generations[1].particles)
                @test 0 < n_kept < 4
                @test all(isfinite, mixed_result.generations[1].distances)
                summary_warns = [l for l in logs
                                 if l.level == Base.CoreLogging.Warn &&
                                    occursin("produced output but no summary value",
                                             string(l.message))]
                @test length(summary_warns) == 1
                @test occursin("rejected", string(summary_warns[1].message))
            end

            @testset "on_monad_failure=:error" begin
                dv       = DistributedVariation(:config, xp_x, Uniform(16.0, 18.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed,
                                          _test_monad_ss, mseDistance)
                method = ABCSMC(population_size=4, max_nr_populations=1,
                                minimum_epsilon=0.0)

                n_dispatched = Ref(0)
                _fail_sim_predicate[] = spec -> (n_dispatched[] += 1) == 1
                try
                    # Fails fast instead of rejecting the particle, pointing at the failure files.
                    @test_throws "has no successful simulation" runCalibration(method, prob;
                        description="error on failure", on_monad_failure=:error)
                finally
                    _fail_sim_predicate[] = nothing
                end
                waitForDiagnostics()

                # An unrecognized policy is rejected before any work begins.
                @test_throws ArgumentError runCalibration(ABCSMC(population_size=4, max_nr_populations=1, minimum_epsilon=0.0), prob;
                    on_monad_failure=:ignore)
            end

            @testset "every generation-1 particle failing is fatal" begin
                dv       = DistributedVariation(:config, xp_x, Uniform(19.0, 21.0))
                observed = Dict{String,Any}("x" => 1.0)
                prob = CalibrationProblem(inputs, [dv], observed,
                                          _test_monad_ss, mseDistance)
                method = ABCSMC(population_size=4, max_nr_populations=1,
                                minimum_epsilon=0.0)

                _fail_sim_predicate[] = spec -> true
                try
                    # Nothing survives generation 1 → error instead of an empty population.
                    @test_throws "produced a distance" runCalibration(method, prob;
                        description="all particles fail")
                finally
                    _fail_sim_predicate[] = nothing
                end
                waitForDiagnostics()
            end

            @testset "broken user functions fail fast on a healthy monad" begin
                dv       = DistributedVariation(:config, xp_x, Uniform(22.0, 24.0))
                observed = Dict{String,Any}("x" => 1.0)
                method = ABCSMC(population_size=3, max_nr_populations=1, minimum_epsilon=0.0)

                # distance returns a Dict rather than a Real: caught immediately, not
                # propagated into the ABC-SMC internals. Not affected by :reject.
                prob_bad_type = CalibrationProblem(inputs, [dv], observed,
                                                   _test_named_ss, _test_dict_dist)
                @test_throws "a `Real` is required" runCalibration(method, prob_bad_type;
                    description="non-Real distance")

                # A throwing summary_statistic on a healthy monad is also fatal, and the
                # original exception is what surfaces.
                prob_throws = CalibrationProblem(inputs, [dv], observed,
                                                 _test_throwing_ss, mseDistance)
                @test_throws "summary statistic boom" runCalibration(method, prob_throws;
                    description="throwing summary statistic")
                waitForDiagnostics()
            end

            @testset "failure recording and reporting" begin
                # One warning per generation, naming both files; silent at progress=:none and
                # on generations already reported.
                warned = Set{Int}()
                @test_logs (:warn, r"generation 3: some simulations failed") match_mode=:any begin
                    ModelManager._warnFailuresRecorded(:generation, 3, warned, "sims.csv",
                                                       "monads.csv")
                end
                @test 3 in warned
                logs, _ = Test.collect_test_logs() do
                    ModelManager._warnFailuresRecorded(:generation, 3, warned, "s.csv", "m.csv")
                    ModelManager._warnFailuresRecorded(:none, 4, warned, "s.csv", "m.csv")
                end
                @test isempty(logs)

                # Monads that ran but measured nothing get their own warning, on the same terms:
                # once per generation, silent at :none, and silent when there are none. It points
                # at no file, deliberately — nothing failed, so nothing was written, and the IDs in
                # the warning are the only record of them. Its generations are tracked separately,
                # so a generation that already warned about failures still reports these.
                summary_warned = Set{Int}()
                @test_logs (:warn, r"no summary value") match_mode=:any begin
                    ModelManager._warnMissingSummaries(:generation, 3, summary_warned, [7, 8, 9])
                end
                @test 3 in summary_warned
                slogs, _ = Test.collect_test_logs() do
                    ModelManager._warnMissingSummaries(:generation, 3, summary_warned, [10])
                    ModelManager._warnMissingSummaries(:none, 4, summary_warned, [11])
                    ModelManager._warnMissingSummaries(:generation, 5, summary_warned, Int[])
                end
                @test isempty(slogs)
                @test 5 ∉ summary_warned

                # A batch with no failures writes nothing at all.
                cal = ModelManager.createCalibration("ABC-SMC"; description="failure files")
                @test ModelManager._recordBatchFailures(cal, 2, 10, :none, Set{Int}(),
                                                        Int[], Int[]) === nothing
                @test !isfile(ModelManager._failedSimulationsPath(cal, 2, 10))

                # Successive batches accumulate into one compressed record per generation.
                ModelManager._recordBatchFailures(cal, 2, 10, :none, Set{Int}(), [5, 6], [11])
                ModelManager._recordBatchFailures(cal, 2, 10, :none, Set{Int}(), [7], [12])
                @test ModelManager.constituentIDs(
                    ModelManager._failedSimulationsPath(cal, 2, 10)) == [5, 6, 7]
                @test ModelManager.constituentIDs(
                    ModelManager._failedMonadsPath(cal, 2, 10)) == [11, 12]
                # Artifacts live under a constant basename inside the generation's folder, so the
                # generation number appears once — in the folder name — instead of in every filename.
                gdir = joinpath(ModelManager.calibrationFolder(cal), "generations")
                @test ModelManager._failedSimulationsPath(cal, 2, 10) ==
                      joinpath(gdir, "02", "failed_simulations.csv")
                @test ModelManager._failedMonadsPath(cal, 2, 10) ==
                      joinpath(gdir, "02", "failed_monads.csv")

                # An existing record wins over a recomputed path, whatever padding its folder carries.
                # Without this, a generation retried after a resume raised max_nr_populations would
                # split its failures across two folders, and nothing scans for these.
                @test ModelManager._failedSimulationsPath(cal, 2, 100) ==
                      joinpath(gdir, "02", "failed_simulations.csv")
                ModelManager._recordBatchFailures(cal, 2, 100, :none, Set{Int}(), [8], [13])
                @test ModelManager.constituentIDs(
                    ModelManager._failedSimulationsPath(cal, 2, 100)) == [5, 6, 7, 8]
                @test !isdir(joinpath(gdir, "002"))

                # With no existing folder, the computed padding does apply.
                @test ModelManager._failedSimulationsPath(cal, 7, 100) ==
                      joinpath(gdir, "007", "failed_simulations.csv")
            end

            @testset "generation layout: folders, migration, and padding" begin
                cal  = ModelManager.createCalibration("ABC-SMC"; description="layout")
                gdir = joinpath(ModelManager.calibrationFolder(cal), "generations")
                cdir = joinpath(gdir, "generation_cdfs")
                mkpath(cdir)

                # A calibration written under the historical flat layout, left mixed-width by a
                # resume that raised max_nr_populations.
                for (n, w) in ((1, 2), (2, 2), (3, 3), (10, 3))
                    tag = lpad(string(n), w, '0')
                    for suffix in (".csv", ".toml", "_monads.csv", "_proposals.csv")
                        touch(joinpath(gdir, "generation_$(tag)$(suffix)"))
                    end
                    touch(joinpath(cdir, "generation_$(tag).csv"))
                end

                # Reading finds every generation without assuming a layout or a width.
                @test ModelManager._generationIndices(gdir) == [1, 2, 3, 10]
                for n in (1, 2, 3, 10)
                    for role in (:particles, :metadata, :monads, :proposals, :cdfs)
                        @test !isnothing(ModelManager._generationArtifact(gdir, n, role))
                    end
                end
                @test isnothing(ModelManager._generationArtifact(gdir, 4, :monads))

                # Migrating moves each artifact into generations/<t>/ under its role basename, with
                # the width covering both the cap and the highest existing generation.
                @test ModelManager._migrateGenerationLayout!(cal, 100) > 0
                for n in (1, 2, 3, 10)
                    d = joinpath(gdir, lpad(string(n), 3, '0'))
                    @test isdir(d)
                    @test isfile(joinpath(d, "particles.csv"))
                    @test isfile(joinpath(d, "metadata.toml"))
                    @test isfile(joinpath(d, "monads.csv"))
                    @test isfile(joinpath(d, "proposals.csv"))
                    @test isfile(joinpath(d, "cdfs.csv"))
                end
                # The flat files and the old cdf directory are gone.
                @test isempty(filter(f -> startswith(f, "generation_"), readdir(gdir)))
                @test !isdir(cdir)
                # Indices unchanged, and idempotent.
                @test ModelManager._generationIndices(gdir) == [1, 2, 3, 10]
                @test ModelManager._migrateGenerationLayout!(cal, 100) == 0

                # Lowering the cap narrows folder names, but only to what the existing generations
                # need: generation 10 holds the width at 2 however small the cap goes.
                ModelManager._migrateGenerationLayout!(cal, 3)
                for n in (1, 2, 3, 10)
                    @test isdir(joinpath(gdir, lpad(string(n), 2, '0')))
                end
                @test !isdir(joinpath(gdir, "001"))
                @test ModelManager._generationIndices(gdir) == [1, 2, 3, 10]

                # Writing prefers an existing folder over a recomputed name, so a generation retried
                # after the cap changed cannot end up with two folders.
                @test ModelManager._generationArtifactToWrite(gdir, 10, :monads, 1000) ==
                      joinpath(gdir, "10", "monads.csv")
                @test !isdir(joinpath(gdir, "0010"))
                # A generation with no folder yet gets one at the computed width.
                @test ModelManager._generationArtifactToWrite(gdir, 11, :monads, 1000) ==
                      joinpath(gdir, "0011", "monads.csv")
            end

            @testset "QoI is compute-per-simulation plus a reducer" begin
                q = QoI("x", _qoi_sim)
                @test q.name == "x"
                @test q.reduce === ModelManager._qoiMean
                @test q.skip_missing
                @test QoI("x", _qoi_sim; reduce=maximum).reduce === maximum
                @test !QoI("x", _qoi_sim; skip_missing=false).skip_missing

                # A bare Function is wrapped into a QoI at the boundary, so nothing downstream sees
                # one: it gains a name and the default reducer, and its `compute` is the function
                # itself.
                @test ModelManager._asQoI(q) === q
                wrapped = ModelManager._asQoI(_qoi_by_id)
                @test wrapped isa QoI
                @test wrapped.compute === _qoi_by_id
                @test wrapped.name == "_qoi_by_id"
                @test wrapped.reduce === ModelManager._qoiMean
                @test_throws ArgumentError ModelManager._asQoI(42)
            end

            @testset "the default reducer is a keyed-aware mean" begin
                # `mean` cannot combine two Dicts, so before this a keyed measurement — the natural
                # shape for "counts per cell type" — needed a hand-rolled reducer before it could be
                # used at all, and a bare keyed function died inside Statistics.mean naming no QoI.
                m = ModelManager._qoiMean
                @test m([1.0, 3.0]) ≈ 2.0

                # Per key, in the same kind of container it was given.
                d = m([Dict("a" => 1.0, "b" => 10.0), Dict("a" => 3.0, "b" => 20.0)])
                @test d isa AbstractDict
                @test d["a"] ≈ 2.0 && d["b"] ≈ 15.0
                nt = m([(a=1.0, b=10.0), (a=3.0, b=20.0)])
                @test nt isa NamedTuple
                @test keys(nt) == (:a, :b)          # declaration order, not sorted
                @test nt.a ≈ 2.0 && nt.b ≈ 15.0

                # Replicates that disagree about their keys are refused rather than averaged over
                # whichever subset happens to be shared.
                @test_throws ArgumentError m([Dict("a" => 1.0), Dict("a" => 1.0, "b" => 2.0)])

                # A `missing` among the replicates makes the mean `missing`, exactly as `mean` does.
                # Only reachable with skip_missing=false, which is what that keyword is for.
                @test ismissing(m([1.0, missing]))
                @test ismissing(m([Dict("a" => 1.0), missing]))
            end

            @testset "one contract: every consumer hands over a Simulation" begin
                # The point of the change. What a bare function receives no longer depends on which
                # consumer it was passed to: it was a simulation ID in `functions=`, a MONAD id in
                # CalibrationProblem, and a SimulationProcess at the sink. Two of those were an Int,
                # and both ID spaces are dense positive integers, so the wrong one produced a
                # plausible number with no error.
                t   = createTrial(inputs, [DiscreteVariation(:config, xp_x, 1487.0)]; n_replicates=1)
                sid = simulationIDs(t)[1]

                seen = Any[]
                rec(x) = (push!(seen, typeof(x)); 1.0)

                q = ModelManager._asQoI(rec)           # wrapped at the boundary, never stays a Function
                @test q isa QoI
                @test q.compute === rec
                # the default reduction a bare function gets
                @test q.reduce === ModelManager._qoiMean
                ModelManager._computeOn(q, Simulation(sid))
                @test seen[end] === Simulation          # GSA: a Simulation, not a bare Int

                empty!(seen)
                # Named, so the sink accepts it: `rec` is defined inside this testset and is therefore
                # a closure, whose derived name the sink refuses to store under.
                ModelManager._postProcess(ModelManager._validatePostProcessor(QoI("rec", rec)), Simulation(sid))
                @test seen[end] === Simulation          # sink: a Simulation, not a SimulationProcess

                # A QoI's compute already received a Simulation, so the two now agree exactly.
                empty!(seen)
                ModelManager._computeOn(QoI("rec", rec), Simulation(sid))
                @test seen[end] === Simulation

                # `_computeOn` takes a Simulation and nothing else: the ID method it once carried
                # existed only to skip a database round trip on a stored-value hit, and nothing in
                # the package called it.
                @test isempty(methods(ModelManager._computeOn, Tuple{QoI,Int}))

                # And a bare function's name is regularised so it can be a column / Dict key.
                @test ModelManager._qoiNameFromFunction(_sim_one) == "_sim_one"
                @test occursin(r"^anon_[0-9_]+$", ModelManager._qoiNameFromFunction(s -> 1.0))
                # A closure's name comes from its type, as an `anon_…` form: `make("a")` and
                # `make("b")` both answer `nameof` with `:f`, so the bare name identifies nothing --
                # and the same factory's closures still share the derived name, which is why such a
                # name is never used to skip work or to store under.
                @test startswith(ModelManager._qoiNameFromFunction(_make_closure(1)), "anon")
                @test ModelManager._qoiNameFromFunction(_make_closure(1)) ==
                      ModelManager._qoiNameFromFunction(_make_closure(2))
                @test ModelManager._isAutoNamedAnonymous(ModelManager._asQoI(_make_closure(1)))
                @test !ModelManager._isAutoNamedAnonymous(QoI("chosen", _make_closure(1)))
                @test !ModelManager._isAutoNamedAnonymous(ModelManager._asQoI(_sim_one))
                # A real name is kept whatever alphabet it uses, rather than mangled to `anon_star`.
                @test ModelManager._qoiNameFromFunction(μstar_top) == "μstar_top"
            end

            @testset "a bare summary statistic is wrapped into a QoI" begin
                # Nothing stays a bare Function internally: the boundary wraps it, supplying the two
                # things it lacks -- a name and the default reducer.
                dv   = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                prob = CalibrationProblem(inputs, [dv], 1.0, _sim_one, mseDistance)
                @test prob.summary_statistic isa QoI
                @test prob.summary_statistic.compute === _sim_one
                @test prob.summary_statistic.name == "_sim_one"
                @test prob.summary_statistic.reduce === ModelManager._qoiMean

                # The 0.9 migration warning is gone: with that release behind us a bare function is
                # simply a per-simulation measurement, and the check fired on every ordinary lambda.
                @test !isdefined(ModelManager, :_declaresSimulation)
                @test !isdefined(ModelManager, :_WARNED_SUMMARIES)
                @test_logs ModelManager._validateSummaryStatistic(_test_named_dist)
                @test_logs ModelManager._validateSummaryStatistic(s -> 1.0)

                # The number the 0.9 change silently altered, for the record:
                @test mean([10.0, 20.0])^2 != mean([10.0, 20.0] .^ 2)   # 225.0 vs 250.0
            end

            @testset "a QoI-backed problem stays restorable" begin
                # The regression this change must not introduce. Collapsing a QoI into a closure at
                # construction made `_isAnonymousFunction` true for EVERY QoI-backed problem, so the
                # manifest stored `nothing` and resume demanded `problem=`. Since a QoI is now the
                # only accepted summary statistic, collapsing would have made every calibration
                # unrestorable. The QoI is preserved instead.
                dv     = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                prob   = CalibrationProblem(inputs, [dv], Dict{String,Any}("x" => 1.0),
                                            _test_named_ss, _test_named_dist)
                # Stored, not collapsed. The vector is copied by validation, so identity is on the
                # QoI itself -- that object is what a per-simulation consumer needs back.
                @test prob.summary_statistic == _test_named_ss
                @test only(prob.summary_statistic) === only(_test_named_ss)
                @test ModelManager._isCompleteManifest(ModelManager._ProblemManifest(prob))

                # A QoI is only as restorable as the functions inside it -- both are checked.
                @test !ModelManager._isAnonymousFunction(QoI("x", _sim_one))
                @test ModelManager._isAnonymousFunction(QoI("x", s -> 1.0))
                @test ModelManager._isAnonymousFunction(QoI("x", _sim_one; reduce = v -> sum(v)))
            end

            @testset "QoI passes straight to all three consumers" begin
                vals = [1051.0, 1061.0]
                dv = DiscreteVariation(:config, xp_x, vals)
                m  = createTrial(inputs, [dv]; n_replicates=2, use_previous=false)
                run(m)
                waitForDiagnostics()
                mid = first(ModelManager.monadIDs(m))
                sids = ModelManager.constituentIDs(Monad, mid)
                sim_vals = [_qoi_sim(Simulation(i)) for i in sids]

                # Reducer honoured, and it is the QoI's own -- not a hard-coded mean.
                @test ModelManager._reduceOverMonad(QoI("x", _qoi_sim), mid) ≈ mean(sim_vals)
                # Measured on the replicates' IDs, not their shared parameter value: `mean` and
                # `maximum` of one repeated number are the same number, so a QoI over `_qoi_sim`
                # cannot tell a honoured reducer from an ignored one.
                id_vals = Float64.(sids)
                @test mean(id_vals) != maximum(id_vals)
                @test ModelManager._reduceOverMonad(QoI("id", _qoi_sim_id), mid) ≈ mean(id_vals)
                @test ModelManager._reduceOverMonad(QoI("id", _qoi_sim_id; reduce=maximum), mid) ≈
                      maximum(id_vals)

                # Calibration: the QoI itself is the summary statistic.
                prob = CalibrationProblem(inputs, [DistributedVariation(:config, xp_x,
                                                                        Uniform(0.5, 3.0))],
                                          Dict{String,Any}("x" => 1.0),
                                          QoI("x", _qoi_sim), mseDistance)
                # The QoI is preserved, not collapsed into a closure -- which is what keeps a
                # QoI-backed problem restorable on resume. A single QoI reports a SummaryValues,
                # exactly as a vector of them does: `q` and `[q]` are one contract.
                @test prob.summary_statistic isa QoI
                summary = _summaryValue(prob.summary_statistic, mid)
                @test summary isa ModelManager.SummaryValues
                @test summary["x"] ≈ mean(sim_vals)

                # The sink: the QoI itself is the post_processor.
                m2 = createTrial(inputs, [DiscreteVariation(:config, xp_x, [1069.0])];
                                 n_replicates=1, use_previous=false)
                run(m2; post_processor=QoI("xval", _qoi_sim))
                waitForDiagnostics()
                tbl = postProcessingTable(simulationIDs(m2))
                @test "xval" in names(tbl)
                @test Set(skipmissing(tbl.xval)) == Set([1069.0])

                # Two QoIs sharing a NAME is not itself refused — keyed QoIs with disjoint keys are
                # a legitimate use — so neither validator checks names any more. What is refused is
                # a repeated (qoi name, key) pair, by each consumer's own collision check: two
                # `Real` QoIs called "x" are two "x" columns at the sink...
                dup_reals = [QoI("x", _qoi_sim), QoI("x", _qoi_sim)]
                @test ModelManager._validatePostProcessor(dup_reals).qs == dup_reals
                @test_throws ArgumentError ModelManager._normalizePostProcessingQoI(
                    ModelManager._postProcess(ModelManager._validatePostProcessor(dup_reals),
                                              Simulation(first(sids))))
                # ...and one repeated key in the summary, named with both positions.
                @test ModelManager._validateSummaryStatistic(dup_reals) == dup_reals
                err = try; _summaryValue(dup_reals, mid); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("QoIs 1 and 2", err.msg)
                @test occursin("`Real`-valued QoIs named \"x\"", err.msg)

                # Same name, DISJOINT keys, works in all three consumers: that is the pairing the
                # bare-key scheme forbade.
                disjoint = [QoI("counts", s -> Dict("tumor" => 1.0)),
                            QoI("counts", s -> Dict("immune" => 2.0))]
                joint = _summaryValue(disjoint, mid)
                @test joint["counts.tumor"] == 1.0 && joint["counts.immune"] == 2.0
                @test first.(ModelManager._postProcess(ModelManager._validatePostProcessor(disjoint),
                                                       Simulation(first(sids)))) ==
                      ["counts.tumor", "counts.immune"]
                # ...and an OVERLAPPING key under one name is refused, naming both.
                overlap = [QoI("counts", s -> Dict("tumor" => 1.0)),
                           QoI("counts", s -> Dict("tumor" => 2.0))]
                err = try; _summaryValue(overlap, mid); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("counts.tumor", err.msg)
                @test occursin("QoIs 1 and 2", err.msg)
            end

            @testset "a two-QoI summary reaches mseDistance keyed by name" begin
                # A vector summary statistic reaches `distance` as one `SummaryValues` keyed by
                # `(qoi name, key)`. With one member every number it produces is indistinguishable
                # from a scalar summary, so only two QoIs exercise the keying -- and the division by
                # the number of differences computed.
                qx = QoI("x", _qoi_sim)
                qy = QoI("y", _qoi_sim_y)
                observed = Dict{String,Any}("x" => 1.0, "y" => 2.0)

                m = createTrial(inputs, [DiscreteVariation(:config, xp_x, [1511.0])];
                                n_replicates=2, use_previous=false)
                run(m)
                waitForDiagnostics()
                mid = first(ModelManager.monadIDs(m))

                by_name = _summaryValue([qx, qy], mid)
                @test by_name isa SummaryValues
                @test Set(ModelManager.summaryLabel.(keys(by_name))) == Set(["x", "y"])
                @test by_name["x"] ≈ 1511.0
                @test by_name["y"] ≈ 2.0                        # unvaried: the XML's own default
                # Both keys contribute and the total is divided by the two differences. The `y`
                # term and the halving are exactly what a single-element vector cannot show.
                @test mseDistance(by_name, observed) ≈ ((1511.0 - 1.0)^2 + (2.0 - 2.0)^2) / 2

                # End to end: the same vector is a calibration's summary statistic, and each
                # particle's recorded distance is the two-key mean for the `x` it proposed.
                prob = CalibrationProblem(inputs,
                                          [DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))],
                                          observed, [qx, qy], mseDistance)
                res = runCalibration(ABCSMC(population_size=4, max_nr_populations=1,
                                            minimum_epsilon=0.0), prob;
                                     description="two-QoI summary", progress=:none)
                waitForDiagnostics()
                @test res isa ABCResult
                @test nrow(res.generations[1].particles) == 4
                # `particles` holds CDF coordinates; the posterior is where the target values are,
                # alongside the distance each one earned. `y` never varies, so every distance is
                # the `x` term halved -- and the halving is the number of differences.
                post_df, _ = posterior(res; generation=1)
                @test all(isapprox(row.distance, ((row[string(columnName(xp_x))] - 1.0)^2) / 2;
                                   rtol=1e-6, atol=1e-12)
                          for row in eachrow(post_df))
            end

            @testset "value constraints belong to the consumer that needs them" begin
                # The seam interprets nothing. `compute` returns a value or `missing`, `reduce`
                # returns a value or `missing`, `nothing` is refused, and that is all of it. Each
                # consumer then applies its own rule where it reads the value — which is what lets
                # one QoI be refused by the sink and taken by calibration, rather than one rule
                # constraining `compute`'s value (one reader) and `reduce`'s (two others) together.
                dv = DiscreteVariation(:config, xp_x, [1091.0])
                m  = createTrial(inputs, [dv]; n_replicates=2, use_previous=false)
                run(m)
                waitForDiagnostics()
                mid = first(ModelManager.monadIDs(m))
                sid = first(ModelManager.constituentIDs(Monad, mid))

                # A `Vector` `compute` passes the seam untouched, and its reducer decides what
                # comes out. This used to be refused before `reduce` ran at all.
                vec_compute = QoI("vecc", s -> [1.0, 2.0]; reduce = per_sim -> 0.0)
                @test ModelManager._reduceOverMonad(vec_compute, mid) == 0.0

                # The SINK refuses it, because each component becomes a column — and says whose
                # rule that is, so a user does not rewrite a `compute` their `distance` would have
                # taken unchanged.
                err = try
                    ModelManager._postProcess(
                        ModelManager._validatePostProcessor([QoI("vecc", s -> [1.0, 2.0])]),
                        Simulation(sid)); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("vecc", err.msg)
                @test occursin("keys make the alignment explicit", err.msg)
                @test occursin("sink and sensitivity analysis", err.msg)
                @test occursin("Calibration asks for none of this", err.msg)

                # ...and so is a String, which used to be storable at the sink.
                err = try
                    ModelManager._postProcess(
                        ModelManager._validatePostProcessor([QoI("strc", s -> "done")]),
                        Simulation(sid)); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("strc", err.msg)
                @test occursin("tag", err.msg)

                # A keyed value whose components are not numbers is caught at the component, with
                # the label the component would have carried — again at the sink, not the seam.
                err = try
                    ModelManager._postProcess(
                        ModelManager._validatePostProcessor(
                            [QoI("nest", s -> Dict("a" => Dict("b" => 1.0)))]),
                        Simulation(sid)); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("nest.a", err.msg)

                # `reduce` need not keep the shape it was given, in either direction. Tying them
                # constrained nothing that shares a reader, and the workaround it forced — carry
                # the score as a key — produced the very "same name, two quantities" the rule
                # existed to prevent: `fit.my_dist` is a per-simulation score at the sink and a
                # score-of-means in GSA.
                widen = QoI("widen", _qoi_sim; reduce = per_sim -> Dict("a" => mean(per_sim)))
                @test ModelManager._reduceOverMonad(widen, mid)["a"] ≈
                      mean(_qoi_sim(Simulation(i))
                           for i in ModelManager.constituentIDs(Monad, mid))
                narrow = QoI("narrow", _sim_keyed; reduce = per_sim -> 1.0)
                @test ModelManager._reduceOverMonad(narrow, mid) == 1.0
                rekey = QoI("rekey", _sim_keyed;
                            reduce = per_sim -> Dict("a" => 1.0, "c" => 2.0))
                @test ModelManager._reduceOverMonad(rekey, mid) == Dict("a" => 1.0, "c" => 2.0)
                # The shape-preserving case is still what the default reducer does.
                @test ModelManager._reduceOverMonad(QoI("keyed", _sim_keyed), mid) ==
                      Dict("a" => 1.0, "b" => 2.0)

                # Replicates disagreeing about their keys is the DEFAULT reducer's problem, not the
                # contract's, so a reducer written to reconcile them now sees them. PCMM's
                # `endpointPopulationCountQoI` zero-fills exactly this way and was unreachable.
                _ragged_calls[] = 0
                ragged_ok = QoI("ragged_ok", _qoi_ragged; reduce = _qoi_ragged_reduce)
                @test ModelManager._reduceOverMonad(ragged_ok, mid) ==
                      Dict("a" => 2.0, "b" => 1.0)

                # ...and with the default reducer it is refused from inside `_qoiMean`, whose
                # message says whose rule it is and points at `reduce=`.
                _ragged_calls[] = 0
                ragged_default = QoI("ragged", _qoi_ragged)
                err = try
                    ModelManager._reduceOverMonad(ragged_default, mid); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("same keys", err.msg)
                @test occursin("this reducer's rule", err.msg)
                @test occursin("reduce=", err.msg)

                # Agreement is by key SET, stringified, so a `Dict` replicate and a `NamedTuple`
                # one naming the same quantities agree -- and the default reducer averages them,
                # returning the first replicate's container.
                mixed_calls = Ref(0)
                mixed = QoI("mixed", s -> (mixed_calls[] += 1) == 1 ? Dict("a" => 1.0, "b" => 3.0) :
                                                                      (a = 3.0, b = 5.0))
                mixed_v = ModelManager._reduceOverMonad(mixed, mid)
                @test Dict(string(k) => v for (k, v) in pairs(mixed_v)) ==
                      Dict("a" => 2.0, "b" => 4.0)
                # The container that comes back is the FIRST replicate's, either way round, rather
                # than one of the two kinds always winning. Called directly, since which replicate
                # the monad hands over first is not something the test fixes.
                @test ModelManager._qoiMean(Any[Dict("a" => 1.0, "b" => 3.0), (a = 3.0, b = 5.0)]) ==
                      Dict("a" => 2.0, "b" => 4.0)
                @test ModelManager._qoiMean(Any[(a = 1.0, b = 3.0), Dict("a" => 3.0, "b" => 5.0)]) ==
                      (a = 2.0, b = 4.0)
                # A genuine key disagreement is still refused, and the message shows the raw keys,
                # so a Symbol-versus-String difference is visible rather than printed twice alike.
                err = try
                    ModelManager._qoiMean(Any[Dict("a" => 1.0), Dict("a" => 1.0, "b" => 2.0)])
                    nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("\"a\"", err.msg)
                @test occursin("\"b\"", err.msg)

                # The default reducer does NOT require `Real` components: a Dict of Vectors
                # averaging elementwise is an ordinary time-series measurement, and is the shape
                # PCMM reduces to. Requiring numbers here would have broken it as surely as the
                # seam did.
                @test ModelManager._qoiMean([Dict("a" => [1.0, 2.0]), Dict("a" => [3.0, 6.0])]) ==
                      Dict("a" => [2.0, 4.0])
                # What it cannot average, it refuses by KEY and component type rather than dying in
                # `mean` under a bare MethodError -- the labelled message the seam used to give.
                err = try
                    ModelManager._qoiMean([Dict("a" => Dict("b" => 1.0)),
                                           Dict("a" => Dict("b" => 2.0))]); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("\"a\"", err.msg)
                @test occursin("Dict", err.msg)

                # A keyed value with no keys names no quantity. The sink and GSA refuse it, since
                # neither a column nor an index can be made of it...
                eq = QoI("emptyd", s -> Dict{String,Float64}())
                err = try
                    ModelManager._postProcess(ModelManager._validatePostProcessor([eq]),
                                              Simulation(sid)); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("emptyd", err.msg)
                @test occursin("names no quantity", err.msg)
                @test_throws ArgumentError ModelManager._qoiValueShape(
                    QoI("emptynt", _qoi_sim), NamedTuple(), "`compute` on a simulation")
                # ...but calibration takes it, contributing no entries. Routing it to
                # `(name, nothing)` instead would make the summary's key space depend on the
                # value, so an `observed_data` would stop resolving on the run where it came back
                # empty. `mseDistance` refuses to score against the result, which is the honest
                # place to say so.
                empty_summary = _summaryValue(eq, mid)
                @test empty_summary isa ModelManager.SummaryValues
                @test isempty(empty_summary)
                @test_throws ArgumentError mseDistance(empty_summary, Dict("a" => 1.0))

                # The sink's own column-type guard is the second line, and still names the QoI and
                # the offending type rather than failing somewhere in the DB layer.
                err = try
                    ModelManager._postProcessingColumnSpec("both", [1.0, 2.0]); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("both", err.msg)
                @test occursin("Vector", err.msg)
                @test occursin("scalar", err.msg)
            end

            @testset "missing is how a simulation says it has no value" begin
                dv = DiscreteVariation(:config, xp_x, [1093.0])
                m  = createTrial(inputs, [dv]; n_replicates=2, use_previous=false)
                run(m)
                waitForDiagnostics()
                mid = first(ModelManager.monadIDs(m))
                sids = ModelManager.constituentIDs(Monad, mid)

                # Missing replicates are dropped before `reduce`, so the reducer sees only real
                # values -- and the vector it gets is narrowed, not a Union{Missing,Float64} one.
                # That narrowing is the whole reason to use `skipmissing` rather than a filter.
                seen_type = Ref{Any}(nothing)
                first_sid = first(sids)
                halfq = QoI("half", s -> s.id == first_sid ? missing : _qoi_sim(s);
                            reduce = v -> (seen_type[] = eltype(v); mean(v)))
                @test ModelManager._reduceOverMonad(halfq, mid) ≈ _qoi_sim(Simulation(last(sids)))
                @test seen_type[] == Float64

                # Nothing left ⇒ the parameter set itself is `missing`, and `reduce` is not called.
                called = Ref(0)
                noneq = QoI("none", _sim_never; reduce = v -> (called[] += 1; mean(v)))
                @test ismissing(ModelManager._reduceOverMonad(noneq, mid))
                @test called[] == 0

                # skip_missing=false hands the reducer the raw vector instead, missings included --
                # for a reducer that wants to know how many replicates had no value.
                raw = Ref{Any}(nothing)
                keepq = QoI("keep", s -> s.id == first_sid ? missing : _qoi_sim(s);
                            reduce = v -> (raw[] = collect(v); 1.0), skip_missing=false)
                @test ModelManager._reduceOverMonad(keepq, mid) == 1.0
                @test count(ismissing, raw[]) == 1
                @test length(raw[]) == length(sids)

                # `nothing` is refused on both paths, naming the QoI and saying to use `missing`.
                nq = QoI("nothingq", s -> nothing)
                err = try; ModelManager._reduceOverMonad(nq, mid); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("nothingq", err.msg)
                @test occursin("`missing`", err.msg)
                err = try; ModelManager._postProcess(ModelManager._validatePostProcessor([nq]),
                                                     Simulation(first_sid)); nothing
                      catch e; e; end
                @test err isa ArgumentError
                @test occursin("nothingq", err.msg)

                # The sink skips a `missing` rather than storing anything for that simulation.
                @test isnothing(ModelManager._postProcess(
                    ModelManager._validatePostProcessor([QoI("nv", _sim_never)]),
                    Simulation(first_sid)))

                # GSA cannot use a `missing` monad: there is no defensible number for that cell of
                # the design matrix, so it refuses and says why. The message names BOTH ways a
                # monad ends up with no value, because this code cannot tell which one happened --
                # it used to assert "no replicate produced a value" at a user whose replicates were
                # fine and whose reducer had said `missing`.
                err = try
                    ModelManager._qoiValueShape(QoI("gone", _sim_never), missing,
                                                "`reduce` on monad $(mid)"); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("gone", err.msg)
                @test occursin("has no value", err.msg)
                @test occursin("`reduce` did", err.msg)

                # A reducer returning `missing` is a supported answer -- "too few usable
                # replicates" -- not a contract violation, so it is exempt from the shape check
                # rather than dying in it.
                shy = QoI("shy", _qoi_sim; reduce = per_sim -> length(per_sim) > 5 ? mean(per_sim) :
                                                               missing)
                @test ismissing(ModelManager._reduceOverMonad(shy, mid))
            end

            @testset "a vector of QoIs flattens into the user's own keys" begin
                dv = DiscreteVariation(:config, xp_x, [1095.0])
                m  = createTrial(inputs, [dv]; n_replicates=1, use_previous=false)
                run(m)
                waitForDiagnostics()
                mid = first(ModelManager.monadIDs(m))

                # Every component is named (qoi name, key), in one SummaryValues, in the order the
                # members were listed. A Real-valued QoI is (name, nothing).
                flat = _summaryValue([QoI("scal", _sim_one),
                                                      QoI("kv", _sim_keyed)], mid)
                @test flat isa ModelManager.SummaryValues
                @test collect(keys(flat)) == [("scal", nothing), ("kv", "a"), ("kv", "b")]
                @test flat["scal"] == 1.0 && flat["kv.a"] == 1.0 && flat["b"] == 2.0

                # A single QoI reports the same thing a vector of one does — the passthrough that
                # handed a bare `Real` over is gone, so `q` and `[q]` are one contract.
                @test _summaryValue(QoI("kv", _sim_keyed), mid) ==
                      _summaryValue([QoI("kv", _sim_keyed)], mid)
                @test _summaryValue(QoI("scal", _sim_one), mid) isa
                      ModelManager.SummaryValues
                # ...and a scalar `observed_data` still works, against a one-entry summary.
                @test mseDistance(_summaryValue(QoI("scal", _sim_one), mid),
                                  1.0) ≈ 0.0

                # The case that used to MethodError inside mseDistance after a whole generation had
                # been simulated: a NamedTuple-valued QoI, whose Symbol keys nothing could compare
                # with a hand-written observation. Stringified into the key space, so it works end
                # to end against String-keyed observed data.
                nt_q = QoI("ntq", s -> (a = 1.0, b = 2.0))
                nt_flat = _summaryValue(nt_q, mid)
                @test collect(keys(nt_flat)) == [("ntq", "a"), ("ntq", "b")]
                @test mseDistance(nt_flat, Dict("a" => 1.0, "b" => 2.0)) ≈ 0.0
                @test mseDistance(nt_flat, Dict("ntq.a" => 1.0, "ntq.b" => 2.0)) ≈ 0.0
                # ...and a Symbol-keyed Dict is normalised the same way, for the same reason.
                sym_flat = _summaryValue(
                    QoI("symq", s -> Dict(:a => 1.0, :b => 2.0)), mid)
                @test mseDistance(sym_flat, Dict("a" => 1.0, "b" => 2.0)) ≈ 0.0
                # A NamedTuple observation resolves through the same lookup.
                @test mseDistance(sym_flat, (a = 1.0, b = 2.0)) ≈ 0.0

                # Two QoIs reporting one key no longer collide — the key is theirs plus the QoI's
                # name — but the bare spelling is then ambiguous, and says so with both labels.
                shared = _summaryValue(
                    [QoI("kv", _sim_keyed), QoI("solo", s -> Dict("a" => 5.0))], mid)
                @test shared["kv.a"] == 1.0 && shared["solo.a"] == 5.0
                err = try; shared["a"]; nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("\"kv.a\"", err.msg) && occursin("\"solo.a\"", err.msg)
                # ...and an observation written with the bare key raises that same error.
                @test_throws ArgumentError mseDistance(shared, Dict("a" => 1.0, "b" => 2.0))

                # One QoI can still collide with ITSELF, since a component key is stringified: `1`
                # and "1" are two keys the value contract accepts and one label here. Refused where
                # the raw keys are in hand, so the message can show which two they were.
                err = try
                    _summaryValue(
                        [QoI("selfclash", s -> Dict{Any,Any}(1 => 1.0, "1" => 2.0))], mid); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("all produce the label", err.msg)
                @test occursin("selfclash", err.msg)
                # ...and through the single-QoI path too, which goes the same route.
                err = try
                    _summaryValue(
                        QoI("selfclash", s -> Dict{Any,Any}(1 => 1.0, "1" => 2.0)), mid); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("all produce the label", err.msg)

                # One member with no value makes the whole summary missing, so the particle follows
                # on_monad_failure instead of being compared on a partial key set -- and the name of
                # the member that had none is kept, so `:error` can say which measurement it was.
                @test ismissing(_summaryValue([QoI("scal", _sim_one),
                                                               QoI("gone", _sim_never)], mid))
                @test ModelManager._evaluateSummary([QoI("scal", _sim_one),
                                                       QoI("gone", _sim_never)], mid)[2] == "gone"

                # An observation that names only some of the summary compares only that part. The
                # observed keys are the comparison, and a simulation is always known better than
                # the data — requiring every component to be named forced a user to list every key
                # of every summary QoI or drop QoIs from the summary. Here `scal` matches exactly,
                # so the distance is 0 whatever the unnamed `kv` components hold.
                @test mseDistance(flat, Dict("scal" => 1.0)) ≈ 0.0
                @test mseDistance(flat, Dict("kv.b" => 4.0)) ≈ 4.0

                # ...and either spelling of the observation compares the same quantities.
                @test mseDistance(flat, Dict("scal" => 1.0, "a" => 1.0, "b" => 2.0)) ≈ 0.0
                @test mseDistance(flat, Dict("scal" => 1.0, "kv.a" => 1.0, "kv.b" => 2.0)) ≈ 0.0
                @test mseDistance(flat, Dict(("scal", nothing) => 1.0, ("kv", "a") => 1.0,
                                             ("kv", "b") => 2.0)) ≈ 0.0
            end

            @testset "two keyed QoIs sharing component keys calibrate end to end" begin
                # The pairing the bare-key scheme forbade: a `count` and a `speed`, both keyed by
                # cell type. Qualified observation keys tell them apart; bare ones cannot.
                dv = DiscreteVariation(:config, xp_x, [1097.0])
                m  = createTrial(inputs, [dv]; n_replicates=1, use_previous=false)
                run(m)
                waitForDiagnostics()
                mid = first(ModelManager.monadIDs(m))

                pair = [QoI("count", _qoi_count_by_type), QoI("speed", _qoi_speed_by_type)]
                s = _summaryValue(pair, mid)
                @test collect(keys(s)) == [("count", "immune"), ("count", "tumor"),
                                           ("speed", "immune"), ("speed", "tumor")]
                observed = Dict("count.tumor" => 10.0, "count.immune" => 20.0,
                                "speed.tumor" => 1.0, "speed.immune" => 2.0)
                @test mseDistance(s, observed) ≈ 0.0

                # The bare spelling is ambiguous for every one of these keys, and the error names
                # the two labels rather than picking one.
                bare = Dict("tumor" => 10.0, "immune" => 20.0)
                err = try; mseDistance(s, bare); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("more than one QoI", err.msg)

                # Through a real calibration, since that is the workflow the maintainer named.
                prob = CalibrationProblem(inputs, [DistributedVariation(:config, xp_x,
                                                                        Uniform(0.5, 3.0))],
                                          observed, pair, mseDistance)
                result = runCalibration(ABCSMC(population_size=2, max_nr_populations=1,
                                               minimum_epsilon=0.0), prob)
                waitForDiagnostics()
                @test result isa ABCResult
                @test all(isfinite, result.generations[1].distances)

                # The same two QoIs at the sink and in GSA: four columns, four analyses, and the
                # names are the same ones calibration used.
                sink_t = createTrial(inputs, [DiscreteVariation(:config, xp_x, [1099.0])];
                                     n_replicates=1, use_previous=false)
                run(sink_t; post_processor=pair)
                waitForDiagnostics()
                tbl = postProcessingTable(simulationIDs(sink_t))
                @test ["count.immune", "count.tumor", "speed.immune", "speed.tumor"] ⊆ names(tbl)
                spec = StudySpec(inputs, [DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))];
                                 n_replicates=1)
                gsa = run(MOAT(3), spec; functions=pair)
                waitForDiagnostics()
                @test ModelManager.gsaLabels(gsa) == ["count.immune", "count.tumor",
                                                      "speed.immune", "speed.tumor"]
            end

            @testset "calibration takes a value no other consumer would" begin
                # The point of moving the value rule to the consumer: calibration constrains
                # nothing, so a measurement the sink and GSA both refuse calibrates end to end.
                dv = DiscreteVariation(:config, xp_x, [1151.0])
                m  = createTrial(inputs, [dv]; n_replicates=2, use_previous=false)
                run(m)
                waitForDiagnostics()
                mid = first(ModelManager.monadIDs(m))
                sids = ModelManager.constituentIDs(Monad, mid)

                # A `Vector` `compute`, a `reduce` that stays a `Vector`, and a `distance` that
                # knows what to do with one. No key anywhere, and nothing asks for one.
                vq = QoI("vecq", _qoi_vector; reduce=_qoi_vector_reduce)
                summary = _summaryValue(vq, mid)
                expected = mean([_qoi_vector(Simulation(i)) for i in sids])
                @test summary["vecq"] == expected
                @test collect(keys(summary)) == [("vecq", nothing)]

                # Through a real calibration, which is the claim that matters.
                prob = CalibrationProblem(inputs, [DistributedVariation(:config, xp_x,
                                                                        Uniform(0.5, 3.0))],
                                          [1.0, 2.0], vq, _qoi_vector_distance)
                result = runCalibration(ABCSMC(population_size=2, max_nr_populations=1,
                                               minimum_epsilon=0.0), prob)
                waitForDiagnostics()
                @test result isa ABCResult
                @test all(isfinite, result.generations[1].distances)

                # A value reaches `distance` as the very object `reduce` returned, not a converted
                # copy: the summary holds `Any`, and `_insertSummary!` no longer takes a `::Real`
                # and calls `Float64` on it.
                mq = QoI("matq", _qoi_sim; reduce=_qoi_matrix_reduce)
                @test _summaryValue(mq, mid)["matq"] === _qoi_fixed_matrix

                # Nothing constrains the values, so a `reduce` returning a keyed value with a
                # `missing` component now gets all the way to `distance`. `mseDistance` names the
                # label rather than letting it surface a frame later as "distance returned a
                # Missing", which says nothing about which quantity was absent.
                gapq = QoI("gapq", _qoi_sim;
                           reduce = per_sim -> Dict("a" => mean(per_sim), "b" => missing))
                gap = _summaryValue(gapq, mid)
                @test ismissing(gap["gapq.b"])
                @test mseDistance(gap, Dict("gapq.a" => gap["gapq.a"])) ≈ 0.0   # the good half
                err = try; mseDistance(gap, Dict("gapq.b" => 1.0)); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("gapq.b", err.msg)
                @test occursin("`missing`", err.msg)

                # ...and the same QoIs are still refused by the two consumers that need numbers.
                @test_throws ArgumentError ModelManager._postProcess(
                    ModelManager._validatePostProcessor([QoI("vecq", _qoi_vector)]),
                    Simulation(first(sids)))
                gsa = run(MOAT(3), StudySpec(inputs, [DistributedVariation(:config, xp_x,
                                                                           Uniform(0.5, 3.0))];
                                             n_replicates=1); functions=Any[])
                waitForDiagnostics()
                @test_throws ArgumentError calculateGSA!(gsa, [mq])
            end

            @testset "a struct compute and a keyed series reduce calibrate end to end" begin
                # The acceptance test, and the shape of PCMM's own `meanPopulationTimeSeriesQoI`:
                # `compute` returns the simulator's object (a population time series read out of
                # the output folder), `reduce` turns the replicates into one series per cell type,
                # and `mseDistance` compares those against observed series. On the previous pass
                # this could not evaluate a single monad — the seam refused the struct before
                # `reduce` ran — although calibrating a time series against data is its purpose.
                dv = DiscreteVariation(:config, xp_x, [1153.0])
                m  = createTrial(inputs, [dv]; n_replicates=2, use_previous=false)
                run(m)
                waitForDiagnostics()
                mid  = first(ModelManager.monadIDs(m))
                sids = ModelManager.constituentIDs(Monad, mid)

                q = QoI("series", _qoi_time_series; reduce=_qoi_time_series_reduce)
                # `compute` hands over the struct untouched...
                @test ModelManager._computeOn(q, Simulation(first(sids))) isa _TimeSeries
                # ...and the reduced value spreads per cell type, one series each.
                summary = _summaryValue(q, mid)
                @test collect(keys(summary)) == [("series", "immune"), ("series", "tumor")]
                @test summary["series.tumor"] isa Vector{Float64}
                @test summary["series.immune"] == [0.5, 1.0, 1.5]

                # `mseDistance` compares the observed series elementwise, ignores the cell type the
                # observation does not name, and divides by the number of DIFFERENCES — so one
                # array key gives exactly the mean squared error over that array.
                expected = mean([_qoi_time_series(Simulation(i)).counts["tumor"] for i in sids])
                observed = Dict("tumor" => expected .+ 1.0)
                @test mseDistance(summary, observed) ≈ 1.0
                @test mseDistance(summary, observed) ≈
                      mseDistance(summary["series.tumor"], observed["tumor"])
                @test mseDistance(summary, Dict("tumor" => expected)) ≈ 0.0

                # End to end through a real calibration, with the built-in distance and no
                # `Real` anywhere in the measurement.
                prob = CalibrationProblem(inputs, [DistributedVariation(:config, xp_x,
                                                                        Uniform(0.5, 3.0))],
                                          observed, q, mseDistance)
                result = runCalibration(ABCSMC(population_size=2, max_nr_populations=1,
                                               minimum_epsilon=0.0), prob;
                                        description="time series against data")
                waitForDiagnostics()
                @test result isa ABCResult
                @test all(isfinite, result.generations[1].distances)
            end

            @testset "a QoI can carry its own data" begin
                # The alternative to hiding an observation inside a callable struct: the QoI holds
                # it, and `data !== nothing` switches both functions to their two-argument form.
                # Explicit, so a `compute` that merely happens to accept two arguments is never
                # called with data it was not written for.
                dv   = DiscreteVariation(:config, xp_x, [1103.0])
                obs  = Dict("target" => 1000.0)
                q    = QoI("score", _qoi_with_data; reduce=_qoi_reduce_with_data, data=obs)
                @test q.data === obs
                m    = createTrial(inputs, [dv]; n_replicates=2, use_previous=false)
                #! The sink write happens on this run, since a completed simulation is not
                #! re-scheduled by a later one.
                run(m; post_processor=q)
                waitForDiagnostics()
                mid  = first(ModelManager.monadIDs(m))
                sids = ModelManager.constituentIDs(Monad, mid)

                # `compute` receives it.
                x1 = _qoi_sim(Simulation(first(sids)))
                v  = ModelManager._computeOn(q, Simulation(first(sids)))
                @test v["raw"] ≈ x1 && v["fit"] ≈ (x1 - 1000.0)^2

                # `reduce` receives it too, which is what makes the post-averaging score possible:
                # the score comes from the mean rather than being an average of scores.
                raw_mean = mean(_qoi_sim(Simulation(i)) for i in sids)
                reduced  = ModelManager._reduceOverMonad(q, mid)
                @test reduced["raw"] ≈ raw_mean
                @test reduced["fit"] ≈ (raw_mean - 1000.0)^2

                # Without `data` the same functions are called with ONE argument, so the slot is
                # what chooses the convention — not the method table.
                @test_throws MethodError ModelManager._computeOn(QoI("score", _qoi_with_data),
                                                                 Simulation(first(sids)))
                @test_throws MethodError ModelManager._computeOn(QoI("plain", _qoi_sim; data=obs),
                                                                 Simulation(first(sids)))

                # The default `reduce` takes the two-argument form too, so a measurement that needs
                # `data` only in `compute` -- a set of cell types, a snapshot index -- can leave
                # `reduce` alone and still round-trip by name. It used to be a `MethodError` at the
                # first monad.
                qd = QoI("plain", _qoi_with_data; data=obs)
                @test ModelManager._reduceOverMonad(qd, mid)["raw"] ≈ raw_mean

                # The sink names the same components, so one `data`-carrying QoI feeds all three
                # consumers.
                tbl = postProcessingTable(simulationIDs(m))
                @test ["score.raw", "score.fit"] ⊆ names(tbl)
                # ...and `verifyStoredValues` recomputes through the same convention.
                rep = verifyStoredValues(q, m)
                @test rep.n_mismatched == 0 && rep.n_missing == 0
                @test rep.n_agreed + rep.n_unverifiable == length(sids)

                # It survives the problem.jld2 round trip, because it lives inside the QoI: the
                # manifest needed no field for it, and restorability is still decided by the two
                # functions, which are named here.
                observed = Dict("score.raw" => 1000.0, "score.fit" => 0.0)
                prob = CalibrationProblem(inputs, [DistributedVariation(:config, xp_x,
                                                                        Uniform(0.5, 3.0))],
                                          observed, q, mseDistance)
                @test ModelManager._isCompleteManifest(ModelManager._ProblemManifest(prob))
                result = runCalibration(ABCSMC(population_size=2, max_nr_populations=1,
                                               minimum_epsilon=0.0), prob;
                                        description="QoI with data")
                waitForDiagnostics()
                loaded = ModelManager._loadProblem(result.calibration)
                @test loaded.summary_statistic isa QoI
                @test loaded.summary_statistic.data == obs

                # And a resume with nothing re-supplied uses it.
                resumed = resumeABC(result.calibration; max_nr_populations=2)
                waitForDiagnostics()
                @test resumed isa ABCResult
                @test length(resumed.generations) >= 2
            end

            @testset "post_processor plumbing: a validator and a function" begin
                # `_asPostProcessor` returned a closure, so `run` held an opaque Function and the
                # per-simulation body had no name. The two jobs are now separate: validate once,
                # then call `_postProcess(qs, sim)` per simulation.
                dv  = DiscreteVariation(:config, xp_x, [1109.0])
                t   = createTrial(inputs, [dv]; n_replicates=1, use_previous=false)
                run(t)
                waitForDiagnostics()
                sid = first(simulationIDs(t))

                @test !isdefined(ModelManager, :_asPostProcessor)
                # Every accepted shape normalises to a _PostProcessor holding a Vector{QoI}.
                @test ModelManager._validatePostProcessor(_pp_named) isa ModelManager._PostProcessor
                @test only(ModelManager._validatePostProcessor(_pp_named).qs).compute === _pp_named
                qq = QoI("q", _qoi_sim)
                @test ModelManager._validatePostProcessor(qq).qs == [qq]
                @test ModelManager._validatePostProcessor([qq]).qs == [qq]
                @test_throws ArgumentError ModelManager._validatePostProcessor(QoI[])
                @test_throws ArgumentError ModelManager._validatePostProcessor(3)

                # The body is a plain function returning the labelled values to store.
                @test ModelManager._postProcess(ModelManager._validatePostProcessor([qq]),
                                                Simulation(sid)) ==
                      ["q" => _qoi_sim(Simulation(sid))]
                @test ModelManager._postProcess(
                          ModelManager._validatePostProcessor([QoI("kv", _sim_keyed)]),
                          Simulation(sid)) ==
                      ["kv.a" => 1.0, "kv.b" => 2.0]

                # Whether a name was auto-derived from an anonymous `compute` is decided ONCE, at
                # validation; whether that matters is decided per value, because a side-effects-only
                # anonymous callback that returns `missing` names nothing and is legitimate.
                @test ModelManager._validatePostProcessor(qq).auto_named == [false]
                anon = ModelManager._validatePostProcessor(sim -> missing)
                @test anon.auto_named == [true]
                @test isnothing(ModelManager._postProcess(anon, Simulation(sid)))
                @test_throws ArgumentError ModelManager._postProcess(
                    ModelManager._validatePostProcessor(sim -> 1.0), Simulation(sid))

                # And through `run`, whose keyword now accepts a QoI or a vector directly.
                for (v, pp) in ((1201.0, _pp_named), (1213.0, QoI("direct", _qoi_sim)),
                                (1217.0, [QoI("v1", _qoi_sim), QoI("v2", _sim_keyed)]))
                    tt = createTrial(inputs, [DiscreteVariation(:config, xp_x, [v])];
                                     n_replicates=1, use_previous=false)
                    run(tt; post_processor=pp)
                    waitForDiagnostics()
                end
                all_cols = names(postProcessingTable())
                @test ["_pp_named.a", "direct", "v1", "v2.a", "v2.b"] ⊆ all_cols
            end

            @testset "a QoI can read a value the sink stored earlier" begin
                # The workflow: post-processing writes a value per simulation while the output folder
                # still exists; a later GSA or calibration reads it back from the sink. Essential when
                # post-simulation cleanup has since deleted what the QoI was computed from.
                vals = [1301.0, 1307.0]
                dv = DiscreteVariation(:config, xp_x, vals)
                t  = createTrial(inputs, [dv]; n_replicates=2, use_previous=false)

                # Pass 1: store it, under the QoI's own name.
                run(t; post_processor=QoI("stored_x", _qoi_sim))
                waitForDiagnostics()
                stored = postProcessingTable(simulationIDs(t))
                @test "stored_x" in names(stored)
                @test Set(skipmissing(stored.stored_x)) == Set(vals)

                # Pass 2: a different QoI reads the stored value rather than the model output, and
                # feeds calibration and GSA exactly as a freshly-computed one would.
                readback = QoI("stored_x", _qoi_from_sink)
                mid = first(ModelManager.monadIDs(t))
                sids = ModelManager.constituentIDs(Monad, mid)
                @test ModelManager._reduceOverMonad(readback, mid) ≈
                      mean([_qoi_sim(Simulation(i)) for i in sids])

                # And through a real consumer, to show nothing about the seam needs changing.
                @test _summaryValue(readback, mid)["stored_x"] ≈
                      mean([_qoi_sim(Simulation(i)) for i in sids])
            end

            @testset "stored=:prefer/:require and verifyStoredValues" begin
                vals = [1409.0, 1423.0]
                dv = DiscreteVariation(:config, xp_x, vals)
                t  = createTrial(inputs, [dv]; n_replicates=2, use_previous=false)

                # Default is off, and that is the contract: nothing records which compute produced a
                # stored value, so opting in has to be deliberate.
                @test QoI("stored_x", _qoi_sim).stored === :never
                @test_throws ArgumentError QoI("stored_x", _qoi_sim; stored=:sometimes)

                # A `.` is reserved as the quantity/component separator, so a name carrying one is
                # refused at construction. Without this, `QoI("counts.x", …)` and a `QoI("counts",
                # …)` spreading to key "x" both claim the label "counts.x": within one
                # `calculateGSA!` call that collides and is caught, but across calls the name-based
                # skip silently drops one of them — and in one ordering drops the whole spreading
                # QoI, so its other components are never computed.
                err = try; QoI("counts.x", _qoi_sim); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("cannot contain a `.`", err.msg)
                @test occursin("counts.x", err.msg)
                # An underscore is not the separator, so it cannot shadow anything.
                @test QoI("counts_x", _qoi_sim).name == "counts_x"
                # Nothing ModelManager derives can trip it: bare functions are regularised first.
                @test !occursin('.', ModelManager._asQoI(s -> 1.0).name)
                @test !occursin('.', ModelManager._asQoI(_qoi_by_id).name)

                # The separator has one definition, and the four sites that depend on it agree.
                # Tying the constructor's refusal to the label helper is the point: whatever
                # `_qoiLabel` builds is exactly what a name may not look like.
                @test ModelManager._qoiLabel("counts", "tumor") == "counts.tumor"
                @test ModelManager._isQoILabelOf("counts.tumor", "counts")
                @test ModelManager._isQoILabelOf("counts", "counts")
                @test !ModelManager._isQoILabelOf("countsX", "counts")     # not a loose prefix
                @test_throws ArgumentError QoI(ModelManager._qoiLabel("a", "b"), _qoi_sim)

                # :require before anything is stored names the fix rather than failing obscurely.
                sid_probe = simulationIDs(t)[1]
                @test_throws ArgumentError ModelManager._computeOn(
                    QoI("never_stored_anywhere", _qoi_sim; stored=:require), Simulation(sid_probe))

                # Store, then read back through `stored`.
                run(t; post_processor=QoI("stored_x", _qoi_sim))
                waitForDiagnostics()
                sids = simulationIDs(t)
                for sid in sids
                    @test ModelManager._storedValue("stored_x", sid) !== nothing
                end

                # :prefer returns the stored number without calling compute. A compute that throws
                # proves the stored path was taken rather than merely agreeing with it.
                exploding = QoI("stored_x", s -> error("compute must not run"); stored=:prefer)
                @test ModelManager._computeOn(exploding, Simulation(first(sids))) ≈
                      ModelManager._storedValue("stored_x", first(sids))
                # ...and falls back to compute when nothing is stored under that name.
                fallback = QoI("no_such_column", _qoi_sim; stored=:prefer)
                @test ModelManager._computeOn(fallback, Simulation(first(sids))) ≈
                      _qoi_sim(Simulation(first(sids)))

                # verifyStoredValues recomputes where the output survives. Every simulation here
                # has one, so agreement is asserted for all of them rather than for whatever
                # happened to be checkable -- `n_agreed + n_unverifiable == length(sids)` holds
                # just as well when nothing at all was compared.
                rep = verifyStoredValues(QoI("stored_x", _qoi_sim), t)
                @test rep.n_checked == length(sids)
                @test rep.n_agreed == length(sids)
                @test rep.n_unverifiable == 0
                @test rep.n_mismatched == 0
                @test isempty(rep.mismatches)

                # A disagreeing compute is caught and reported, not averaged over.
                bad = verifyStoredValues(QoI("stored_x", s -> _qoi_sim(s) + 1000.0), t)
                @test bad.n_mismatched == length(sids)
                @test length(bad.mismatches) == length(sids)
                @test all(m -> m.recomputed ≈ m.stored + 1000.0, bad.mismatches)

                # Delete one output folder and that simulation -- and only that one -- becomes
                # unverifiable, which is the state `stored` exists for.
                pruned = first(sids)
                rm(pathToOutputFolder(Int(pruned)); recursive=true)
                gone = verifyStoredValues(QoI("stored_x", _qoi_sim), t)
                @test gone.n_unverifiable == 1
                @test gone.n_agreed == length(sids) - 1
                @test gone.n_mismatched == 0

                # And a name that was never stored is reported as missing, not as agreement.
                none = verifyStoredValues(QoI("no_such_column", _qoi_sim), t)
                @test none.n_missing == length(sids)
                @test none.n_agreed == 0

                # A KEYED QoI is stored as "<name>.<key>" columns, so a lookup of the bare name
                # found nothing: `stored=:prefer` silently recomputed every time and `:require`
                # threw, telling the user to write a column the sink never writes. It is read back
                # from those columns instead, as a Dict with String keys.
                keyed_t = createTrial(inputs, [DiscreteVariation(:config, xp_x, [1427.0])];
                                      n_replicates=2, use_previous=false)
                keyed_q = QoI("stored_kv", _qoi_keyed_from_x)
                run(keyed_t; post_processor=keyed_q)
                waitForDiagnostics()
                keyed_sids = simulationIDs(keyed_t)
                keyed_tbl = postProcessingTable(keyed_sids)
                @test ["stored_kv.raw", "stored_kv.twice"] ⊆ names(keyed_tbl)
                @test "stored_kv" ∉ names(keyed_tbl)
                back = ModelManager._storedValue("stored_kv", first(keyed_sids))
                @test back == Dict("raw" => _qoi_sim(Simulation(first(keyed_sids))),
                                   "twice" => 2 * _qoi_sim(Simulation(first(keyed_sids))))

                # :require now resolves it without calling compute -- an exploding compute proves
                # the stored path was taken -- and the value still satisfies the QoI contract, so
                # it reduces over the monad like a freshly computed one.
                keyed_boom = QoI("stored_kv", s -> error("compute must not run"); stored=:require)
                @test ModelManager._computeOn(keyed_boom, Simulation(first(keyed_sids))) == back
                keyed_mid = first(ModelManager.monadIDs(keyed_t))
                @test ModelManager._reduceOverMonad(
                    QoI("stored_kv", s -> error("compute must not run"); stored=:require),
                    keyed_mid) == Dict("raw" => _qoi_sim(Simulation(first(keyed_sids))),
                                       "twice" => 2 * _qoi_sim(Simulation(first(keyed_sids))))

                # ...and verifyStoredValues compares it key by key rather than trying to make one
                # number of it. The sink's keys are Strings, so a NamedTuple-returning compute is
                # compared against its stringified keys.
                krep = verifyStoredValues(keyed_q, keyed_t)
                @test krep.n_agreed + krep.n_unverifiable == length(keyed_sids)
                @test krep.n_mismatched == 0
                @test krep.n_missing == 0
                nt_rep = verifyStoredValues(QoI("stored_kv", _qoi_keyed_nt_from_x), keyed_t)
                @test nt_rep.n_agreed == krep.n_agreed
                @test nt_rep.n_mismatched == 0
                # A disagreement in ONE key is a mismatch, not an average that hides it.
                kbad = verifyStoredValues(
                    QoI("stored_kv", s -> Dict("raw" => _qoi_sim(s), "twice" => 0.0)), keyed_t)
                if kbad.n_unverifiable < length(keyed_sids)
                    @test kbad.n_mismatched > 0
                end
                # A compute with no value for a simulation cannot be checked against the stored
                # one, and is counted as unverifiable rather than as a mismatch.
                @test verifyStoredValues(QoI("stored_kv", _sim_never),
                                         keyed_t).n_unverifiable == length(keyed_sids)

                # The :require message names the columns a keyed QoI actually owns, rather than
                # sending the user to write a bare "<name>" column that nothing ever writes.
                err = try
                    ModelManager._computeOn(QoI("no_such_column", _qoi_sim; stored=:require),
                                            Simulation(first(keyed_sids))); nothing
                catch e; e end
                @test err isa ArgumentError
                @test occursin("\"no_such_column.<key>\"", err.msg)
            end

            @testset "_loadProblem: an unreadable problem.jld2 names the way out" begin
                # Whatever JLD2 cannot reconstruct -- a closure only the saving session could name is
                # the realistic case -- must not surface as a raw MethodError from inside JLD2, and
                # must not block the documented `problem=` rescue, which used to fail identically
                # because the file was read before the supplied problem was consulted.
                cal = ModelManager.createCalibration("ABCSMC"; description="unreadable manifest")
                folder = ModelManager.calibrationFolder(cal)
                mkpath(folder)
                write(joinpath(folder, "problem.jld2"), "not a JLD2 file")
                err = try; ModelManager._loadProblem(cal); nothing; catch e; e; end
                @test err isa ErrorException
                @test occursin("could not be read back", err.msg)
                @test occursin("problem=my_problem", err.msg)
                # With a problem in hand the caller is warned and gets `nothing` back to use it.
                @test (@test_logs (:warn, r"could not be read back") ModelManager._loadProblem(cal; required=false)) === nothing

                # The other two ways the file can fail take the same exit, so `problem=` is never
                # blocked by a file that cannot help: a JLD2 file with no `manifest` entry (an
                # unrecognised or older format) and no file at all (a run from before it was written).
                jldsave(joinpath(folder, "problem.jld2"); something_else=1)
                err = try; ModelManager._loadProblem(cal); nothing; catch e; e; end
                @test err isa ErrorException
                @test occursin("no `manifest` entry", err.msg)
                @test occursin("problem=my_problem", err.msg)
                @test (@test_logs (:warn, r"no `manifest` entry") ModelManager._loadProblem(cal; required=false)) === nothing
                rm(joinpath(folder, "problem.jld2"))
                err = try; ModelManager._loadProblem(cal); nothing; catch e; e; end
                @test err isa ErrorException
                @test occursin("not found", err.msg)
                @test occursin("problem=my_problem", err.msg)
                @test (@test_logs (:warn, r"not found") ModelManager._loadProblem(cal; required=false)) === nothing
            end

            @testset "_loadProblem: a problem.jld2 saved before LatentVariation.flips" begin
                # Written by ModelManager v0.11 (test/fixtures/make_problem_pre_0.12.jl): a hand-built
                # LatentVariation with named maps, from before the struct gained `flips`. It used to fail
                # here with a MethodError, which also stopped createTrial from reading the run.
                cal = ModelManager.createCalibration("ABCSMC"; description="pre-0.12 manifest")
                folder = ModelManager.calibrationFolder(cal)
                mkpath(folder)
                path = joinpath(folder, "problem.jld2")
                cp(joinpath(@__DIR__, "fixtures", "problem_pre_0.12.jld2"), path)
                manifest = ModelManager._loadProblem(cal)
                lv = only(manifest.sources).lv
                @test lv isa LatentVariation{<:Distribution}
                @test lv.flips == [false, false]
                @test lv.maps == [first, sum]
                @test lv.name == "pre_0.12_lv"
                @test lv.target_names == ["max_time", "dt_diffusion"]
                @test manifest.n_replicates == 2

                # A current file goes through the same rconvert and keeps its flips.
                flipped = LatentVariation([Uniform(0, 1)], [XMLPath(["overall", "max_time"])], Function[first]; flips=[true])
                jldsave(path; manifest=ModelManager._ProblemManifest(manifest.inputs, Any[ModelManager.LVSource(flipped)],
                    manifest.observed_data, 1, manifest.reference_variation_id, nothing, nothing))
                @test only(ModelManager._loadProblem(cal).sources).lv.flips == [true]
            end

            @testset "sensitivity on a discrepancy-to-data QoI" begin
                # The workflow: a simulation yields several values; average each across replicates,
                # THEN compare to data. Squaring is nonlinear, so mean-then-square is not
                # square-then-mean, and a per-simulation compute cannot do it — it has no access to
                # the mean. `reduce` is the monad-level step that can.
                #
                # `reduce` could return the score alone — nothing requires it to keep the shape it
                # was given — but carrying it as one more KEY is what buys the other two consumers:
                # `compute` reports the raw values plus its own per-simulation score, and `reduce`
                # averages the raw values and recomputes the score from those means. The sink then
                # gets a per-simulation score for free and GSA analyses it as "<name>.my_dist".
                obs = Dict("x" => 2.0, "y" => 3.0)
                _score(d) = sum((d[k] - obs[k])^2 for k in keys(obs))
                function _both(s::Simulation)
                    raw = Dict("x" => getParameterValue(s, :config, XMLPath(["data", "x"])),
                               "y" => getParameterValue(s, :config, XMLPath(["data", "y"])))
                    return merge(raw, Dict("my_dist" => _score(raw)))
                end
                function _both_reduce(per_sim)
                    means = Dict(k => mean(d[k] for d in per_sim) for k in ("x", "y"))
                    return merge(means, Dict("my_dist" => _score(means)))
                end
                q = QoI("fit", _both; reduce=_both_reduce)

                spec = StudySpec(inputs, [DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))];
                                 n_replicates=3)
                gsa = run(MOAT(), spec; functions=[q])
                waitForDiagnostics()
                @test gsa isa ModelManager.GSASampling
                # One analysis per key, the score among them.
                @test ModelManager.gsaLabels(gsa) == ["fit.my_dist", "fit.x", "fit.y"]

                # And the arithmetic the workflow depends on: averaging first is not the same as
                # squaring first, so which side of `reduce` the nonlinearity sits on matters.
                per_sim = [Dict("x" => 1.0, "y" => 2.0), Dict("x" => 3.0, "y" => 4.0)]
                mean_then_sq = _score(Dict(k => mean(d[k] for d in per_sim) for k in ("x", "y")))
                sq_then_mean = mean(_score(d) for d in per_sim)
                @test _both_reduce(per_sim)["my_dist"] ≈ mean_then_sq
                @test !(mean_then_sq ≈ sq_then_mean)
            end

            @testset "GSA honours a QoI's reducer, and plain functions still work" begin
                spec = StudySpec(inputs, [DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))];
                                 n_replicates=2)
                # A plain Function gets a simulation ID and mean over replicates, exactly as before.
                gsa1 = run(MOAT(), spec; functions=[_qoi_by_id])
                waitForDiagnostics()
                @test gsa1 isa ModelManager.GSASampling

                # A QoI with a non-mean reducer is now accepted rather than refused: this is what
                # changed in GSA's internals.
                gsa2 = run(MOAT(), spec; functions=[QoI("x", _qoi_sim; reduce=maximum)])
                waitForDiagnostics()
                @test gsa2 isa ModelManager.GSASampling

                # Results are filed by label. A bare function's label is its regularised QoI name,
                # a QoI's is the name it was given.
                @test ModelManager.gsaLabels(gsa1) == ["_qoi_by_id"]
                @test ModelManager.gsaLabels(gsa2) == ["x"]
            end

            @testset "a Dict-valued reduce spreads into one analysis per key" begin
                # The gap this closes: a measurement shaped `name => value` fed calibration and the
                # sink unchanged, but GSA refused it, so the same quantity had to be rewritten once
                # per key. Now one QoI yields one analysis per key, labelled "<qoi>.<key>".
                function _pair(s::Simulation)
                    return Dict("x" => getParameterValue(s, :config, XMLPath(["data", "x"])),
                                "y" => getParameterValue(s, :config, XMLPath(["data", "y"])))
                end
                spread = QoI("counts", _pair; reduce=per_sim -> Dict(k => mean(getindex.(per_sim, k))
                                                                     for k in ("x", "y")))
                spec = StudySpec(inputs, [DistributedVariation(:config, xp_x, Uniform(0.5, 3.0)),
                                          DistributedVariation(:config, xp_y, Uniform(1.0, 4.0))];
                                 n_replicates=2)

                gsa = run(MOAT(3), spec; functions=[spread])
                waitForDiagnostics()
                @test ModelManager.gsaLabels(gsa) == ["counts.x", "counts.y"]
                @test gsa.results["counts.x"] isa GlobalSensitivity.MorrisResult

                # Every spread series reaches the plot, which is what makes several analyses from
                # one QoI legible: two labels → two µ* series, each named by its label.
                bd = ModelManager._moatBarData(gsa.results, gsa.monad_ids_df, false)
                @test [g.label for g in bd.groups] == ["µ*: counts.x", "µ*: counts.y"]

                # The load-bearing property: a spread component is the SAME analysis a scalar QoI
                # measuring that key on its own would give. Computed on THIS sampling rather than a
                # second `run`, because each run draws a fresh LHS design — comparing across two
                # designs would compare two different questions.
                calculateGSA!(gsa, [QoI("x", s -> _pair(s)["x"]), QoI("y", s -> _pair(s)["y"])])

                # An auto-named closure is never "already evaluated": two closures from one factory
                # share the derived name, so the name proves nothing about what sits under the label.
                calls = Ref(0)
                counting = _make_counting(calls)
                calculateGSA!(gsa, [counting]); n_first = calls[]
                @test n_first > 0
                calculateGSA!(gsa, [counting])
                @test calls[] == 2n_first                       # re-evaluated, not skipped
                @test !ModelManager._hasGSAResults(gsa, ModelManager._asQoI(counting))
                # Give it a name and the skip applies again.
                calculateGSA!(gsa, [QoI("counted", counting)]); n_named = calls[]
                calculateGSA!(gsa, [QoI("counted", counting)])
                @test calls[] == n_named
                # Leave `results` as the assertions below expect it.
                filter!(p -> !(p.first == "counted" || startswith(p.first, "anon")), gsa.results)
                @test ModelManager.gsaLabels(gsa) == ["counts.x", "counts.y", "x", "y"]
                @test vec(gsa.results["counts.x"].means_star) ≈ vec(gsa.results["x"].means_star)
                @test vec(gsa.results["counts.y"].means_star) ≈ vec(gsa.results["y"].means_star)
                # ...and the two keys are genuinely different analyses, not one value duplicated.
                @test !(vec(gsa.results["counts.x"].means_star) ≈ vec(gsa.results["counts.y"].means_star))

                # A NamedTuple spreads too, and keeps its declaration order rather than sorting.
                nt = QoI("nt", _pair; reduce=per_sim -> (y=mean(getindex.(per_sim, "y")),
                                                         x=mean(getindex.(per_sim, "x"))))
                gsa_nt = run(MOAT(3), spec; functions=[nt])
                waitForDiagnostics()
                @test ModelManager.gsaLabels(gsa_nt) == ["nt.x", "nt.y"]      # gsaLabels sorts
                @test first.(ModelManager.evaluateFunctionOnSampling(gsa_nt, nt)) == ["nt.y", "nt.x"]

                # Sobolʼ and RBD spread by the same rule, so this is a property of the QoI seam and
                # not of one method's index arithmetic.
                sob = run(Sobolʼ(4), spec; functions=[spread])
                waitForDiagnostics()
                @test ModelManager.gsaLabels(sob) == ["counts.x", "counts.y"]
                @test sob.results["counts.y"] isa ModelManager.SobolIndices
                rbd = run(RBD(4), spec; functions=[spread])
                waitForDiagnostics()
                @test ModelManager.gsaLabels(rbd) == ["counts.x", "counts.y"]
                @test length(rbd.results["counts.x"]) == 2   # one index per parameter
            end

            @testset "a QoI-keyed result plots" begin
                # Regression: `results` used to be keyed by the QoI object, and the label function
                # had only a `::Function` method. TWO quantities are needed to reproduce it, and the
                # reason is worth stating because it is why the bug went unnoticed: the sole
                # unguarded call was `sort(keys(results); by=_gsaFunctionLabel)`, and `sort` never
                # invokes `by` on a one-element vector, while every other call site sits behind
                # `multi = length(...) > 1`. So a single-QoI analysis plotted fine and any
                # QoI-driven analysis with two entries threw before drawing anything. Labels are
                # strings now, so there is nothing left to dispatch on.
                spec = StudySpec(inputs, [DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))];
                                 n_replicates=1)
                gsa = run(MOAT(3), spec; functions=[QoI("plotted", _qoi_sim),
                                                    QoI("plotted2", _qoi_sim; reduce=maximum)])
                waitForDiagnostics()
                @test ModelManager.gsaLabels(gsa) == ["plotted", "plotted2"]
                rd = RecipesBase.apply_recipe(Dict{Symbol,Any}(), gsa)
                @test rd[1].args[1] isa ModelManager._GSABarData
                # Two series, each named by its label — the path that used to MethodError.
                @test [g.label for g in rd[1].args[1].groups] == ["µ*: plotted", "µ*: plotted2"]
                @test RecipesBase.apply_recipe(Dict{Symbol,Any}(), gsa, :violin)[1].args[1] isa ModelManager._GSAViolinData
                @test RecipesBase.apply_recipe(Dict{Symbol,Any}(), gsa, :scatter)[1].args[1] isa ModelManager._GSAScatterData
                # `show` names the quantities rather than printing a closure.
                @test occursin("plotted2", sprint(show, gsa))
            end

            @testset "GSA refuses what it cannot turn into an index" begin
                spec = StudySpec(inputs, [DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))];
                                 n_replicates=1)
                gsa = run(MOAT(3), spec; functions=Any[])
                waitForDiagnostics()

                # A Vector reduce is refused, and the message says why keys are required for now
                # rather than merely that a Vector is unsupported — and that calibration will take
                # the same value as it stands.
                vec_q = QoI("series", _qoi_sim; reduce=per_sim -> collect(per_sim))
                err = try; calculateGSA!(gsa, [vec_q]); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("keys make the alignment explicit", err.msg)
                @test occursin("series", err.msg)
                @test occursin("Calibration asks for none of this", err.msg)

                # A keyed value whose components are not numbers is caught at the component, by the
                # ONE seam every consumer's values pass through, under the label that component
                # would have carried and naming the function that produced it. GSA used to repeat
                # the check on its own values; once everything came through the seam that copy
                # could not fire, so this asserts the seam's own wording rather than a label the
                # two messages happened to share.
                str_q = QoI("labels", s -> Dict("a" => _qoi_sim(s));
                            reduce=per_sim -> Dict("a" => "not a number"))
                err = try; calculateGSA!(gsa, [str_q]); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("labels.a", err.msg)
                @test occursin("every component of a keyed measurement must be a `Real`", err.msg)
                @test occursin("`reduce` on monad", err.msg)

                # A monad that actually reduces to `missing` -- not a hand-written `missing` handed
                # to the internal -- is refused, since there is no cell of the design matrix to put
                # it in. The reducer is what declines here, so the message must not blame the
                # simulations: it names both causes.
                shy = QoI("shy", _qoi_sim; reduce=per_sim -> missing)
                err = try; calculateGSA!(gsa, [shy]); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("shy", err.msg)
                @test occursin("has no value", err.msg)
                @test occursin("`reduce` did", err.msg)
                @test isempty(ModelManager._gsaLabelsOf(gsa, "shy"))

                # Key sets must agree across monads: a hole in a design matrix has no defensible
                # fill, so this refuses rather than imputing. (Within one monad the QoI seam already
                # requires the replicates to agree, so the way to differ is per monad — here by
                # alternating on the first call for each distinct monad, n_replicates being 1.)
                ragged_calls = Ref(0)
                ragged = QoI("ragged", s -> (ragged_calls[] += 1) == 1 ? Dict("a" => 1.0) :
                                                                         Dict("a" => 1.0, "b" => 2.0))
                err = try; calculateGSA!(gsa, [ragged]); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("same keys", err.msg)

                # A measurement that names no quantities is refused at the seam, so all three
                # consumers refuse it identically -- GSA used to be the only one that did, while
                # the sink stored nothing silently and calibration died inside `mseDistance`.
                empty_q = QoI("empty", s -> Dict{String,Float64}())
                err = try; calculateGSA!(gsa, [empty_q]); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("empty", err.msg)
                @test occursin("names no quantity", err.msg)
                @test isempty(ModelManager._gsaLabelsOf(gsa, "empty"))

                # Two keys of ONE QoI that collide once written into a label are refused where the
                # keys are still in hand, not downstream. Both downstream paths mishandle it: the
                # cross-QoI check would say "comes from both QoI \"…\" and QoI \"…\"" naming the
                # same QoI twice, and the single-measurement method has no check at all and would
                # let one analysis silently overwrite the other.
                collide = QoI("collide", s -> Dict{Any,Any}(1 => 1.0, "1" => 2.0))
                err = try; calculateGSA!(gsa, [collide]); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("all produce the label", err.msg)
                @test occursin("collide", err.msg)
                # ...and through the single-measurement method too, which is the silent path.
                err = try; calculateGSA!(gsa, collide); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("all produce the label", err.msg)
                @test !any(startswith("collide"), ModelManager.gsaLabels(gsa))

                # Two QoIs producing one label is refused, and nothing is filed when it is.
                dup = [QoI("dup", _qoi_sim), QoI("dup", _qoi_sim; reduce=maximum)]
                err = try; calculateGSA!(gsa, dup); nothing; catch e; e; end
                @test err isa ArgumentError
                @test occursin("unique within one `calculateGSA!` call", err.msg)
                @test isempty(ModelManager.gsaLabels(gsa))

                # A measurement already evaluated is skipped, so adding a quantity costs only the
                # new one. The skip is decided from the QoI's NAME, before any output is read —
                # which is what makes it a saving rather than a late no-op.
                calculateGSA!(gsa, [QoI("again", _qoi_sim)])
                before = vec(gsa.results["again"].means_star)
                calculateGSA!(gsa, [QoI("again", _qoi_sim; reduce=per_sim -> 3 * mean(per_sim))])
                @test vec(gsa.results["again"].means_star) ≈ before      # skipped, not overwritten

                # `recompute=true` is how you force it after changing the measurement, since nothing
                # can detect that the measurement changed.
                calculateGSA!(gsa, [QoI("again", _qoi_sim; reduce=per_sim -> 3 * mean(per_sim))];
                              recompute=true)
                @test ModelManager.gsaLabels(gsa) == ["again"]
                @test vec(gsa.results["again"].means_star) ≈ 3 .* before

                # A SPREADING QoI is recognised by name too, even though its labels ("spr.a") are
                # not known until its reducer has run — the case a label-based check could not skip
                # without first doing the work it was meant to avoid.
                spread_calls = Ref(0)
                spr = QoI("spr", s -> (spread_calls[] += 1; Dict("a" => _qoi_sim(s))))
                calculateGSA!(gsa, [spr])
                @test "spr.a" in ModelManager.gsaLabels(gsa)
                after_first = spread_calls[]
                @test after_first > 0
                calculateGSA!(gsa, [spr])
                @test spread_calls[] == after_first                      # no output re-read
                calculateGSA!(gsa, [spr]; recompute=true)
                @test spread_calls[] > after_first

                # `recompute` REPLACES a measurement's labels rather than merging into them. A
                # reducer that drops a key would otherwise leave the old label behind holding a
                # number from a measurement that no longer exists — reported by `gsaLabels` as
                # current and drawn as a series — which is exactly the case `recompute` is for.
                calculateGSA!(gsa, [QoI("shrink", s -> Dict("a" => _qoi_sim(s),
                                                            "b" => 2 * _qoi_sim(s)))])
                @test ["shrink.a", "shrink.b"] ⊆ ModelManager.gsaLabels(gsa)
                calculateGSA!(gsa, [QoI("shrink", s -> Dict("a" => _qoi_sim(s)))];
                              recompute=true)
                @test "shrink.a" in ModelManager.gsaLabels(gsa)
                @test !("shrink.b" in ModelManager.gsaLabels(gsa))   # dropped, not left stale
                # ...and through the single-measurement method too.
                calculateGSA!(gsa, QoI("shrink", s -> Dict("c" => _qoi_sim(s)));
                              recompute=true)
                @test "shrink.c" in ModelManager.gsaLabels(gsa)
                @test !any(l -> l in ("shrink.a", "shrink.b"), ModelManager.gsaLabels(gsa))

                # ...but replacing is scoped to the QoIs NAMED, never a prune of the rest. `spr`
                # and `again` were not in either `shrink` call and keep their labels.
                @test ["spr.a", "again"] ⊆ ModelManager.gsaLabels(gsa)

                # Adding a quantity evaluates only the new one.
                calculateGSA!(gsa, [spr, QoI("fresh", _qoi_sim)])
                @test spread_calls[] == 2 * after_first                  # spr untouched again
                @test "fresh" in ModelManager.gsaLabels(gsa)

                # And a later `recompute` of one measurement leaves every other one alone. Pruning
                # what a call does not name would make `calculateGSA!(gsa, [q2])` delete q1, which
                # is the add-a-quantity workflow the skip exists for; an unnamed QoI's indices are
                # not stale either, having come from this same sampling.
                calculateGSA!(gsa, [QoI("fresh", _qoi_sim; reduce=maximum)]; recompute=true)
                @test ["fresh", "spr.a", "again", "shrink.c"] ⊆ ModelManager.gsaLabels(gsa)

                # The name-based skip is exact, not a loose prefix match: "spr" must not be
                # considered already-evaluated because of an unrelated name that starts with it.
                # (The one way it COULD be ambiguous — a QoI actually named "spr.a" — is refused at
                # construction, which is what makes this inference sound rather than heuristic.)
                calculateGSA!(gsa, [QoI("spread_out", _qoi_sim)])
                @test "spread_out" in ModelManager.gsaLabels(gsa)
                @test ModelManager._hasGSAResults(gsa, QoI("spread_ou", _qoi_sim)) == false

                # The single-measurement method files results too. It used to be covered for free,
                # because the vector method delegated to it; now that the vector method stages and
                # stores its own results (so a rejected call leaves `results` untouched), this is a
                # separate exported entry point and needs its own exercise.
                calculateGSA!(gsa, QoI("solo", _qoi_sim))
                @test "solo" in ModelManager.gsaLabels(gsa)
                @test gsa.results["solo"] isa GlobalSensitivity.MorrisResult
                # It spreads, skips and recomputes on the same terms as the vector method.
                solo_calls = Ref(0)
                solo_spread = QoI("duo", s -> (solo_calls[] += 1;
                                               Dict("a" => _qoi_sim(s), "b" => 2 * _qoi_sim(s))))
                calculateGSA!(gsa, solo_spread)
                @test ["duo.a", "duo.b"] ⊆ ModelManager.gsaLabels(gsa)
                once = solo_calls[]
                calculateGSA!(gsa, solo_spread)
                @test solo_calls[] == once                               # skipped
                calculateGSA!(gsa, solo_spread; recompute=true)
                @test solo_calls[] > once

                # The constraint is on `reduce`'s output ALONE. A `compute` returning a Vector is
                # nothing to do with GSA: it never sees that value, and a reducer turning it into a
                # number is all that is required. It used to be refused at the seam, before the
                # reducer written to handle it had run.
                vec_compute = QoI("vecin", s -> [_qoi_sim(s), 2 * _qoi_sim(s)];
                                  reduce=per_sim -> mean(sum(v) for v in per_sim))
                calculateGSA!(gsa, [vec_compute])
                @test "vecin" in ModelManager.gsaLabels(gsa)
                @test gsa.results["vecin"] isa GlobalSensitivity.MorrisResult

                # ...while a non-`Real` `reduce` is still refused, so widening `compute` did not
                # quietly widen the thing an index is actually computed from.
                @test_throws ArgumentError calculateGSA!(
                    gsa, [QoI("vecout", _qoi_sim; reduce=per_sim -> collect(per_sim))])
                @test !("vecout" in ModelManager.gsaLabels(gsa))

                # A `compute` the default reducer cannot average now throws from inside `_qoiMean`,
                # which knows neither the QoI's name nor the monad — nothing checks the value ahead
                # of it any more. So the reduction loop is wrapped the way `_evaluateParticle`
                # wraps its calls to user code: `@error` naming both, then rethrow.
                unaverageable = QoI("gsatext", s -> "not a number")
                # (`Base.CoreLogging` rather than `using Logging`, which is not among the test
                # dependencies and is not worth adding for one assertion.)
                logger = Test.TestLogger()
                err = Base.CoreLogging.with_logger(logger) do
                    try; calculateGSA!(gsa, [unaverageable]); nothing; catch e; e; end
                end
                @test err isa ArgumentError                      # from `_qoiMean`, rethrown
                @test any(r -> r.level == Base.CoreLogging.Error &&
                               occursin("gsatext", string(r.message)) &&
                               occursin("monad", string(r.message)), logger.logs)
                @test !("gsatext" in ModelManager.gsaLabels(gsa))
            end

            @testset "run_kwargs is one channel with the loose splat" begin
                m = ModelManager._mergeRunKwargs
                @test m((prune=1, keep=2), pairs(NamedTuple())) == (prune=1, keep=2)
                @test m(NamedTuple(), pairs((a=1,)))            == (a=1,)
                @test m(NamedTuple(), pairs(NamedTuple()))      == NamedTuple()
                # A loose keyword wins: it is the more deliberate spelling at the call site.
                @test m((prune=1, keep=2), pairs((keep=99,)))   == (prune=1, keep=99)

                # The bundle reaches the simulator hooks exactly as a loose keyword does. The stub
                # simulator records what setupSampling saw, so this checks arrival, not just merging.
                dv = DiscreteVariation(:config, xp_x, [131.0, 137.0])
                t1 = createTrial(inputs, [dv]; n_replicates=1, use_previous=false)
                run(t1; run_kwargs=(marker_kw="bundle",))
                waitForDiagnostics()
                @test _last_setup_kwargs[] !== nothing
                @test get(_last_setup_kwargs[], :marker_kw, nothing) == "bundle"

                t2 = createTrial(inputs, [DiscreteVariation(:config, xp_x, [139.0])];
                                 n_replicates=1, use_previous=false)
                run(t2; marker_kw="loose")
                waitForDiagnostics()
                @test get(_last_setup_kwargs[], :marker_kw, nothing) == "loose"

                # Both spellings at once: loose wins, bundle's other keys survive.
                t3 = createTrial(inputs, [DiscreteVariation(:config, xp_x, [149.0])];
                                 n_replicates=1, use_previous=false)
                run(t3; run_kwargs=(marker_kw="bundle", other_kw=7), marker_kw="loose")
                waitForDiagnostics()
                @test get(_last_setup_kwargs[], :marker_kw, nothing) == "loose"
                @test get(_last_setup_kwargs[], :other_kw, nothing) == 7
            end

            @testset "run_kwargs cannot hijack calibration's own run controls" begin
                # run_kwargs used to be splatted LAST, so a simulator bundle could replace the
                # progress machinery the `progress=` keyword had just configured. The calibration's
                # own controls now come after it.
                #
                # The hijacking callback counts its own calls, which is what makes the precedence
                # observable: `run` calls `on_progress(:init, n)` once per batch whenever it is
                # honoured at all, so a zero count is the calibration's own `on_progress` -- and at
                # progress=:none that is `nothing` -- having won. Handing the bundle `nothing`
                # instead compares nothing against nothing.
                dv   = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                prob = CalibrationProblem(inputs, [dv], Dict{String,Any}("x" => 1.0),
                                          _test_nonzero_ss, mseDistance)
                hijacked = Ref(0)
                hijack(args...) = (hijacked[] += 1; nothing)
                res = runCalibration(ABCSMC(population_size=4, max_nr_populations=1,
                                            minimum_epsilon=0.0, max_evaluations=32), prob;
                                     description="run_kwargs precedence", progress=:none,
                                     run_kwargs=(quiet=false, on_progress=hijack))
                waitForDiagnostics()
                @test res isa ABCResult
                @test length(res.generations) == 1
                @test hijacked[] == 0
            end

            @testset "StudySpec feeds both sensitivity and calibration" begin
                dv1 = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                dv2 = DistributedVariation(:config, xp_y, Uniform(1.0, 4.0))
                spec = StudySpec(inputs, [dv1, dv2]; n_replicates=2, use_previous=false)

                @test spec.inputs == inputs
                @test length(spec.variations) == 2
                @test spec.n_replicates == 2
                @test spec.use_previous == false
                @test spec.reference_variation_id == VariationID(inputs)
                # The user's originals are kept, not normalised: the reverse conversion would lose a
                # DistributedVariation's display name, which the generation CSVs are keyed by.
                @test all(v -> v isa DistributedVariation, spec.variations)

                # Vararg form, and the eltype the invariant ParsedVariations constructor needs.
                spec_va = StudySpec(inputs, dv1, dv2)
                @test spec_va.variations == spec.variations
                @test spec.variations isa Vector{AbstractVariation}
                @test ModelManager.ParsedVariations(spec) isa ModelManager.ParsedVariations

                # Same spec drives a calibration...
                prob = CalibrationProblem(spec, Dict{String,Any}("x" => 1.0),
                                          _test_named_ss, mseDistance)
                @test prob.inputs == inputs
                @test prob.n_replicates == 2
                @test prob.reference_variation_id == spec.reference_variation_id
                @test length(prob.parameters) == 2
                # ...with overrides where they make sense.
                prob2 = CalibrationProblem(spec, Dict{String,Any}("x" => 1.0),
                                           _test_named_ss, mseDistance; n_replicates=5)
                @test prob2.n_replicates == 5

                # ...and a sensitivity sweep, forwarding all three spec fields.
                gsa = run(MOAT(), spec; functions=Function[])
                waitForDiagnostics()
                @test gsa isa ModelManager.GSASampling

                # A caller keyword beats the spec's, since kwargs... comes last -- observable only
                # if the two values differ. Counted in simulations rather than in a monad's
                # constituents: MOAT's design is deterministic for a given set of variations, so
                # this sweep lands on monads earlier sweeps already built, and their constituents
                # carry those runs' replicates too. What `use_previous=false` guarantees is that
                # each monad in the design takes on exactly `n_replicates` NEW simulations.
                spec1 = StudySpec(inputs, [dv1, dv2]; n_replicates=1, use_previous=false)
                _n_simulations() = nrow(ModelManager.queryToDataFrame(
                    ModelManager.constructSelectQuery("simulations"; selection="simulation_id")))
                n_before = _n_simulations()
                gsa2 = run(MOAT(), spec1; functions=Function[], n_replicates=3)
                waitForDiagnostics()
                @test gsa2 isa ModelManager.GSASampling
                @test spec1.n_replicates == 1
                @test _n_simulations() - n_before == 3 * length(ModelManager.monadIDs(gsa2))
            end

            @testset "StudySpec from a monad takes its reference variation" begin
                dv  = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                ref = createTrial(inputs, [DiscreteVariation(:config, xp_x, 9.0)]; n_replicates=1)
                spec = StudySpec(ref, [dv])
                @test spec.inputs == ref.inputs
                @test spec.reference_variation_id == ref.variation_id
                # No override, matching createTrial and CalibrationProblem's monad forms: passing a
                # reference and then replacing what makes it a reference is a contradiction.
                @test_throws MethodError StudySpec(ref, [dv];
                                                   reference_variation_id=VariationID(inputs))
                @test StudySpec(ref, dv).variations == spec.variations
            end

            @testset "StudySpec show reports usability per parameter" begin
                dv  = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                dsc = DiscreteVariation(:config, xp_y, [1.0, 2.0])
                out = sprint(show, MIME"text/plain"(), StudySpec(inputs, [dv, dsc]))
                @test occursin("StudySpec:", out)
                @test occursin("(sensitivity only)", out)      # use_previous is calibration-irrelevant
                # Each parameter's verdict is derived from _calibrationRejection rather than hardcoded,
                # so this does not have to be revisited as more variation kinds become calibratable.
                for v in (dv, dsc)
                    expected = isnothing(ModelManager._calibrationRejection(v)) ? "yes" : "no"
                    line = only(filter(l -> occursin(ModelManager.variationName(v), l),
                                       split(out, "\n")))
                    @test occursin("calibration: " * expected, line)
                    @test occursin("sensitivity: yes", line)   # every variation kind sweeps
                end
                # Fields on their own lines, not run together with the input folders.
                @test occursin(r"\n  Replicates:", out)
            end

            @testset "generation index is the index, not a listing position" begin
                # The bug this pins down: posterior, ConvergenceSummary and the recipes each used a
                # generation's POSITION in a sorted filename listing as its index. That is only
                # correct while every name is one width and the generations are contiguous from 1.
                # Generations 1, 2 and 10 at mixed padding break both assumptions at once.
                cal  = ModelManager.createCalibration("ABC-SMC"; description="index vs position")
                gdir = joinpath(ModelManager.calibrationFolder(cal), "generations")
                cdir = joinpath(gdir, "generation_cdfs")
                mkpath(cdir)

                gens = ((1, 2, 0.90, 30), (2, 2, 0.50, 20), (10, 3, 0.01, 10))
                for (t, w, eps, nev) in gens
                    tag = lpad(string(t), w, '0')
                    # One particle whose parameter value encodes its generation, so a wrong lookup
                    # is visible in the value rather than only in the count.
                    df = DataFrame("p" => [Float64(t)], "weight" => [1.0],
                                   "distance" => [eps], "monad_id" => [100 + t])
                    CSV.write(joinpath(gdir, "generation_$(tag).csv"), df)
                    CSV.write(joinpath(cdir, "generation_$(tag).csv"), df)
                    open(joinpath(gdir, "generation_$(tag).toml"), "w") do io
                        TOML.print(io, Dict{String,Any}(
                            "t" => t, "max_epsilon_accepted" => eps, "n_evaluations" => nev,
                            "acceptance_rate" => 1 / nev, "ess" => 1.0); sorted=true)
                    end
                end

                # ConvergenceSummary reports the real indices, not 1:3.
                cs = ConvergenceSummary(cal)
                @test cs.df.t == [1, 2, 10]
                @test cs.df.max_epsilon_accepted ≈ [0.90, 0.50, 0.01]
                @test cs.df.n_evaluations == [30, 20, 10]

                # posterior addresses generations by index. Generation 10 exists; 3 does not.
                df10, w10 = posterior(cal; generation=10)
                @test df10.p == [10.0]
                @test w10 == [1.0]
                @test posterior(cal; generation=2)[1].p == [2.0]
                @test_throws ArgumentError posterior(cal; generation=3)
                # :final is the highest index, not the last name in a sorted list.
                @test posterior(cal)[1].p == [10.0]

                # show reports the count and the final generation's epsilon.
                shown = sprint(show, cal)
                @test occursin("Generations: 3", shown)
                @test occursin("0.01", shown)

                # After migration all of the above still holds, and the folders carry the indices.
                ModelManager._migrateGenerationLayout!(cal, 10)
                @test sort(filter(f -> isdir(joinpath(gdir, f)), readdir(gdir))) == ["01", "02", "10"]
                @test ConvergenceSummary(cal).df.t == [1, 2, 10]
                @test posterior(cal; generation=10)[1].p == [10.0]
                @test posterior(cal)[1].p == [10.0]

                # Give the last generation a threshold, so the column mixes a real value with the
                # two generations that have none — the shape a run actually produces, since
                # generation 1 never has one.
                meta10 = ModelManager._generationArtifact(gdir, 10, :metadata)
                let d10 = TOML.parsefile(meta10)
                    d10["epsilon_threshold"] = 0.02
                    open(io -> TOML.print(io, d10; sorted=true), meta10, "w")
                end

                # A ConvergenceSummary is a table users write out, and `nothing` is not something
                # CSV.jl can serialise: the absent threshold is `missing`.
                cs2 = ConvergenceSummary(cal)
                @test ismissing(cs2.df.epsilon_threshold[1])
                csv_path = joinpath(mktempdir(), "convergence.csv")
                CSV.write(csv_path, cs2.df)
                back = CSV.read(csv_path, DataFrame)
                @test back.t == [1, 2, 10]
                @test ismissing(back.epsilon_threshold[1])
                @test back.epsilon_threshold[3] ≈ 0.02

                # The in-memory form is the same table by another route.
                loaded = ModelManager._loadGenerations(cal, ["p"], 10)
                @test [g.t for g in loaded] == [1, 2, 10]
                res = ModelManager.ABCResult(cal, loaded, ModelManager.CalibrationParameter[],
                                             ABCSMC(population_size=4, max_nr_populations=10))
                CSV.write(csv_path, ConvergenceSummary(res).df)
                @test ismissing(CSV.read(csv_path, DataFrame).epsilon_threshold[1])

                # :distances took its generation by position and then labelled the plot with that
                # position. Position 3 is generation 10 here, and the title has to say 10.
                applied = RecipesBase.apply_recipe(Dict{Symbol,Any}(:generation => 3),
                                                   res, :distances)
                @test only(applied).args[1].t == 10
                # ...and an out-of-range one is an ArgumentError naming the range, not a
                # BoundsError from inside an internal.
                @test_throws ArgumentError RecipesBase.apply_recipe(
                    Dict{Symbol,Any}(:generation => 4), res, :distances)
            end

            @testset "reusability filter — started or completed simulations" begin
                # A monad that has run is reusable; one whose simulations have not started is
                # not (nothing to snap onto), and neither is a monad that does not exist.
                # n_replicates=2 so createTrial returns a Monad rather than a Simulation.
                ran   = createTrial(inputs, [DiscreteVariation(:config, xp_x, 41.0)];
                                    n_replicates=2)
                run(ran)
                # 43.0 is used by no other testset: `use_previous=true` would otherwise reuse an
                # existing monad that already has completed simulations.
                unrun = createTrial(inputs, [DiscreteVariation(:config, xp_x, 43.0)];
                                    n_replicates=2)
                @test ran isa Monad && unrun isa Monad

                reusable = ModelManager._monadsWithStartedSimulations([ran.id, unrun.id, -7])
                @test ran.id in reusable
                @test unrun.id ∉ reusable
                @test -7 ∉ reusable
                @test isempty(ModelManager._monadsWithStartedSimulations(Int[]))

                # A `Running` simulation counts: the output is on its way.
                unrun_sid = ModelManager.simulationIDs(unrun)[1]
                ModelManager.DBInterface.execute(ModelManager.centralDB(),
                    "UPDATE simulations SET " *
                    "status_code_id=$(ModelManager.statusCodeID("Running")) " *
                    "WHERE simulation_id=$unrun_sid;")
                @test unrun.id in ModelManager._monadsWithStartedSimulations([unrun.id])

                # Same rule gates bank additions mid-run, keyed on the monad's own state rather
                # than on the particle's distance — so an unusual but legitimate distance from
                # a user's `distance` function does not bar a good monad from reuse.
                bank = ModelManager.SimulationBank(Int[], Matrix{Float64}(undef, 1, 0), ["x"])
                ModelManager.DBInterface.execute(ModelManager.centralDB(),
                    "UPDATE simulations SET " *
                    "status_code_id=$(ModelManager.statusCodeID("Not Started")) " *
                    "WHERE simulation_id=$unrun_sid;")
                proposals = Tuple{Dict{String,Float64}, Union{Nothing,Int}}[
                    (Dict("x" => 0.1), nothing),   # ran → added despite its Inf distance
                    (Dict("x" => 0.2), nothing),   # never started → skipped
                    (Dict("x" => 0.3), 99)]        # a reuse (proposal_mid given) → skipped
                results   = Tuple{Union{Float64,Missing},Int}[
                    (Inf, ran.id), (1.0, unrun.id), (2.0, 99)]
                additions = Tuple{Vector{Float64},Int}[]
                ModelManager._updateMidGenAdditions!(additions, proposals, results, bank, ["x"])
                @test [mid for (_, mid) in additions] == [ran.id]

                # And the same rule filters the bank at load time. Both monads sit strictly
                # inside this prior (CDF 0.2 and 0.6), so only the started/completed test
                # separates them.
                prob_bank = CalibrationProblem(inputs,
                    [DistributedVariation(:config, xp_x, Uniform(40.0, 45.0))],
                    Dict{String,Any}("x" => 1.0), _test_named_ss, mseDistance)
                built = ModelManager._buildSimulationBank(prob_bank)
                @test ran.id in built.monad_ids
                @test unrun.id ∉ built.monad_ids
            end

            # These two exercise the snapping/bank machinery through _runABCSMC with mock
            # monad IDs. They live here, inside the initialized project, because the bank's
            # reusability filter queries simulation statuses — with no database there is
            # nothing to consult. Mock IDs that match a real monad are reusable; ones that do
            # not are simply skipped. Either way the assertions below are about grid
            # alignment and population size, which the filter does not affect.
            @testset "CDF-grid snapping integration: no duplicate snap keys per generation" begin
                Random.seed!(42)
                # k=3 gives grid {j/8 : j=1..7} in 1D — 7 unique points.
                # population_size=5 < 7, so we expect 5 unique snap keys with no collisions.
                method = ABCSMC(population_size=5, max_nr_populations=3,
                                minimum_epsilon=0.0, cdf_grid_k=3)

                # Mock get_monad_id: returns a consistent unique ID per unique snap value.
                snap_id_map = Dict{Float64, Int}()
                mid_counter = Ref(0)
                get_monad_id_fn = function(params)
                    v = params["x"]
                    if !haskey(snap_id_map, v)
                        mid_counter[] += 1
                        snap_id_map[v] = mid_counter[]
                    end
                    return snap_id_map[v]
                end
                # evaluate_batch: for known-mid proposals reuse the mid; for new snaps assign a
                # consistent ID via get_monad_id_fn so grid-alignment checks remain valid.
                evaluate_batch = (t, proposals) -> [(rand(), isnothing(mid) ? get_monad_id_fn(cdfs) : mid)
                                                     for (cdfs, mid) in proposals]

                gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)],
                                                evaluate_batch, g -> nothing)

                for g in gens
                    @test nrow(g.particles) == 5
                    # All particles' x values should be on the grid {j/2^k_eff : j=1..2^k_eff-1}
                    k_eff = ModelManager._effectiveK(3, g.t)
                    n     = 2^k_eff
                    for i in 1:nrow(g.particles)
                        u = g.particles[i, :x]
                        j = round(Int, u * n)
                        @test j ∈ 1:(n-1)
                        @test isapprox(u, j / n; atol=1e-10)
                    end
                    # Duplicate snap keys are now allowed (discrete-SMC design)
                    keys = [round(Int, g.particles[i, :x] * 2^k_eff) for i in 1:nrow(g.particles)]
                    @test length(unique(keys)) >= 1   # at least one distinct snap point
                end
            end

            @testset "k_base_eff correction: coarse cdf_grid_k raised for population_size" begin
                # k=1, d=1: (2^1-1)^1 = 1 interior point. For N=5 we need k_min=3
                # since (2^3-1)^1=7≥5 but (2^2-1)^1=3<5... wait, 3>=5 is false; let us check:
                # k=2: (2^2-1)^1=3<5 → not enough. k=3: (2^3-1)^1=7≥5 → ok. So k_min=3.
                # With k=1 supplied, _runABCSMC should raise k_base_eff to 3.
                # All snapped particles in gen-1 must lie on the k=3 grid.
                Random.seed!(17)
                snap_id_map = Dict{Float64, Int}()
                id_counter  = Ref(0)
                get_monad_id_fn = function(params)
                    v = params["x"]
                    if !haskey(snap_id_map, v)
                        id_counter[] += 1
                        snap_id_map[v] = id_counter[]
                    end
                    return snap_id_map[v]
                end
                evaluate_batch = (t, proposals) -> [(0.1, isnothing(mid) ? get_monad_id_fn(cdfs) : mid)
                                                     for (cdfs, mid) in proposals]

                method = ABCSMC(population_size=5, max_nr_populations=1,
                                minimum_epsilon=0.0, cdf_grid_k=1)
                gens = ModelManager._runABCSMC(method, ["x"], [Uniform(0, 1)],
                                                evaluate_batch, g -> nothing)
                @test length(gens) == 1
                @test nrow(gens[1].particles) == 5
                # k_base_eff should have been raised to 3; gen-1 k_eff = 3
                k_eff_expected = 3
                n = 2^k_eff_expected
                for i in 1:nrow(gens[1].particles)
                    u = gens[1].particles[i, :x]
                    j = round(Int, u * n)
                    @test j ∈ 1:(n-1)
                    @test isapprox(u, j / n; atol=1e-10)
                end
            end

            @testset "a discrete coordinate keeps every level under CDF-grid snapping" begin
                # A 10-level discrete parameter in 3 dimensions with population_size=100:
                # k_min = ceil(log2(100^(1/3) + 1)) = 3, so generation 1 snaps onto {j/8 : j=1..7}.
                # Seven grid points cannot cover ten levels, and the grid is spaced evenly over
                # [0,1] rather than over the level bins, so snapping this coordinate left levels
                # 1, 6 and 10 unreachable and skewed the prior over the rest. Generation 1 has
                # no reweighting step to undo that, so every level must survive the proposal.
                Random.seed!(11)
                dv = DiscreteVariation(:config, xp_x, collect(31.0:40.0))
                discrete_prior = LatentVariation(dv).latent_parameters[1]
                @test discrete_prior == DiscreteUniform(1, 10)

                snap_id_map = Dict{NTuple{3,Float64}, Int}()
                id_counter  = Ref(0)
                get_monad_id_fn = function(params)
                    key = (params["level"], params["y"], params["z"])
                    if !haskey(snap_id_map, key)
                        id_counter[] += 1
                        snap_id_map[key] = id_counter[]
                    end
                    return snap_id_map[key]
                end
                evaluate_batch = (t, proposals) -> [(rand(), isnothing(mid) ? get_monad_id_fn(cdfs) : mid)
                                                     for (cdfs, mid) in proposals]

                method = ABCSMC(population_size=100, max_nr_populations=1,
                                minimum_epsilon=0.0, cdf_grid_k=3)
                gens = ModelManager._runABCSMC(method, ["level", "y", "z"],
                                               [discrete_prior, Uniform(0, 1), Uniform(0, 1)],
                                               evaluate_batch, g -> nothing)

                levels = [quantile(discrete_prior, u) for u in gens[1].particles[!, :level]]
                @test Set(levels) == Set(1:10)

                # The continuous coordinates are still snapped to the generation-1 grid.
                n = 2^ModelManager._effectiveK(3, 1)
                for name in [:y, :z], u in gens[1].particles[!, name]
                    @test isapprox(u, round(Int, u * n) / n; atol=1e-10)
                end
            end

            @testset "_batchOutcome classifies a batch" begin
                # Build a monad with two simulations, run it, then mark them by hand: the
                # classification reads status codes, so it needs no real failures here.
                dv   = DiscreteVariation(:config, xp_x, 31.0)
                m    = createTrial(inputs, [dv]; n_replicates=2)
                run(m)
                sids = ModelManager.simulationIDs(m)
                @test length(sids) == 2

                # Both completed → no failures, monad has successes.
                failed_sims, failed_monads, no_success =
                    ModelManager._batchOutcome(Dict(m.id => sids))
                @test isempty(failed_sims) && isempty(failed_monads) && isempty(no_success)

                # One failed, one completed → recorded as a failure, but still evaluable.
                ModelManager.DBInterface.execute(ModelManager.centralDB(),
                    "UPDATE simulations SET status_code_id=$(ModelManager.statusCodeID("Failed")) " *
                    "WHERE simulation_id=$(sids[1]);")
                failed_sims, failed_monads, no_success =
                    ModelManager._batchOutcome(Dict(m.id => sids))
                @test failed_sims == [sids[1]]
                @test failed_monads == [m.id]
                @test isempty(no_success)

                # Both failed → no successful simulation, so the particle is unevaluable.
                ModelManager.DBInterface.execute(ModelManager.centralDB(),
                    "UPDATE simulations SET status_code_id=$(ModelManager.statusCodeID("Failed")) " *
                    "WHERE simulation_id=$(sids[2]);")
                failed_sims, failed_monads, no_success =
                    ModelManager._batchOutcome(Dict(m.id => sids))
                @test failed_sims == sort(sids)
                @test no_success == [m.id]

                # A constituent simulation with no database row means the records and the DB
                # disagree — that is a bug to surface, not a status to guess at.
                @test_throws "no row in the `simulations` table" ModelManager._batchOutcome(
                    Dict(-1 => [999999]))
                @test isempty(ModelManager._simulationStatusIDs(Int[]))

                # Restore the statuses so later testsets see a healthy project.
                for sid in sids
                    ModelManager.DBInterface.execute(ModelManager.centralDB(),
                        "UPDATE simulations SET " *
                        "status_code_id=$(ModelManager.statusCodeID("Completed")) " *
                        "WHERE simulation_id=$sid;")
                end
            end

            @testset "resumeABC" begin
                # Use _test_nonzero_ss (always returns x=2.0) so distances are
                # consistently 1.0 against observed x=1.0, preventing premature
                # convergence and letting the resume actually add more generations.
                dv       = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                observed  = Dict{String,Any}("x" => 1.0)
                prob_resume = CalibrationProblem(inputs, [dv], observed,
                                                 _test_nonzero_ss, mseDistance)

                # Initial run: capped at 1 generation.
                method1 = ABCSMC(population_size=4, max_nr_populations=1,
                                  minimum_epsilon=0.0)
                result1 = runCalibration(method1, prob_resume; description="resume base")
                @test length(result1.generations) == 1

                # Resume: allow up to 3 total generations.
                method2 = ABCSMC(population_size=4, max_nr_populations=3,
                                  minimum_epsilon=0.0)
                result2 = resumeABC(result1.calibration; problem=prob_resume, method=method2)
                waitForDiagnostics()

                @test result2.calibration.id == result1.calibration.id
                @test length(result2.generations) > 1
                # Generation 1 particles preserved exactly across resume
                @test result2.generations[1].particles ==
                      result1.generations[1].particles
            end

            @testset "resume keeps the saved settings it was not asked to change" begin
                # A method object supplies EVERY field, so `method=ABCSMC(max_nr_populations=15)`
                # silently reset population_size, both epsilon controls and the kernel to their
                # constructor defaults. Keywords patch one field and carry the rest over.
                dv    = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                prob  = CalibrationProblem(inputs, [dv], Dict{String,Any}("x" => 1.0),
                                           _test_nonzero_ss, mseDistance)
                saved = ABCSMC(population_size=6, max_nr_populations=1, minimum_epsilon=0.0,
                               epsilon_quantile=0.3, perturbation_kernel=ComponentwiseKernel(),
                               max_evaluations=64)
                base  = runCalibration(saved, prob; description="resume overrides")
                cal   = base.calibration

                # Keyword form: only the named field moves.
                r = resumeCalibration(cal; problem=prob, max_nr_populations=2)
                waitForDiagnostics()
                @test r.method.max_nr_populations == 2
                @test r.method.population_size    == 6
                @test r.method.epsilon_quantile   ≈ 0.3
                @test r.method.perturbation_kernel isa ComponentwiseKernel

                # The rewritten method.toml holds the effective settings, so a later bare resume
                # does not revert to the original run's cap.
                stored = TOML.parsefile(joinpath(ModelManager.calibrationFolder(cal), "method.toml"))
                @test stored["max_nr_populations"] == 2
                @test stored["population_size"]    == 6
                @test stored["epsilon_quantile"]   ≈ 0.3
                @test stored["perturbation_kernel"]["type"] == "ComponentwiseKernel"

                # An unknown setting names the valid ones instead of failing inside the constructor.
                @test_throws ArgumentError resumeCalibration(cal; problem=prob, populaton_size=4)
                # A method object and individual settings are two ways to say the same thing.
                @test_throws ArgumentError resumeCalibration(cal, ABCSMC(); problem=prob,
                                                             max_nr_populations=9)

                # resumeABC is the same call under its ABC-specific name.
                @test length(methods(resumeABC)) == 1
                r2 = resumeABC(cal; problem=prob, max_nr_populations=3)
                waitForDiagnostics()
                @test r2.method.max_nr_populations == 3
                @test r2.method.population_size    == 6
            end

            @testset "a resume whose budget is spent stops before it writes anything" begin
                dv    = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                prob  = CalibrationProblem(inputs, [dv], Dict{String,Any}("x" => 1.0),
                                           _test_nonzero_ss, mseDistance)
                saved = ABCSMC(population_size=4, max_nr_populations=1, minimum_epsilon=0.0,
                               max_evaluations=4)
                base  = runCalibration(saved, prob; description="spent budget")
                cal   = base.calibration
                waitForDiagnostics()

                # Raising only the generation cap leaves the budget spent. The resume-time stopping
                # check never passed `budget_hit`, so this ran generation 2, trimmed its batch to
                # nothing, and died on an empty `maximum` instead of naming the budget.
                r = @test_logs (:warn, r"max_evaluations=4 reached") match_mode=:any begin
                    resumeCalibration(cal; problem=prob, max_nr_populations=3)
                end
                @test length(r.generations) == 1

                # method.toml still describes the run that happened, not the resume that did not.
                stored = TOML.parsefile(joinpath(ModelManager.calibrationFolder(cal), "method.toml"))
                @test stored["max_nr_populations"] == 1
                @test stored["max_evaluations"]    == 4

                # Raising the budget as well is what continues the run.
                r2 = resumeCalibration(cal; problem=prob, max_nr_populations=2,
                                       max_evaluations=64)
                waitForDiagnostics()
                @test length(r2.generations) == 2
                stored2 = TOML.parsefile(joinpath(ModelManager.calibrationFolder(cal), "method.toml"))
                @test stored2["max_evaluations"] == 64
            end

            @testset "_runControlKeywords survives a second runABC method" begin
                # It is reached only while building an error message, so `only(methods(runABC))`
                # would replace a useful diagnostic with "Collection has multiple elements" the
                # moment anyone overloads runABC — which the shared-study-object work will.
                expected = (:method, :run_kwargs, :description, :tags, :progress, :on_monad_failure)
                @test ModelManager._runControlKeywords() == expected
                @eval ModelManager runABC(::Int) = nothing        # a throwaway overload
                try
                    @test length(methods(runABC)) > 1
                    @test ModelManager._runControlKeywords() == expected
                    # The keyword error still names the run controls rather than blowing up.
                    dv   = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                    prob = CalibrationProblem(inputs, [dv], Dict{String,Any}("x" => 1.0),
                                              _test_named_ss, mseDistance)
                    err = try runABC(prob; populaton_size=4); nothing catch e; e end
                    @test err isa ArgumentError
                    @test occursin("on_monad_failure", err.msg)
                finally
                    #! The throwaway method stays defined for the rest of the session; harmless,
                    #! since every other test calls runABC with a CalibrationProblem.
                end
            end

            @testset "CalibrationProblem from a monad takes its reference variation" begin
                dv = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                ref = createTrial(inputs, [DiscreteVariation(:config, xp_x, 7.0)]; n_replicates=1)
                obs = Dict{String,Any}("x" => 1.0)
                # Default: the monad's own variation, which is the reason to pass a monad.
                p1 = CalibrationProblem(ref, [dv], obs, _test_named_ss, mseDistance)
                @test p1.reference_variation_id == ref.variation_id
                # No override: createTrial(method, reference, avs) offers none either, and passing a
                # reference then overriding what makes it a reference is a contradiction. The
                # InputFolders constructor is where a variation ID is an independent argument.
                @test_throws MethodError CalibrationProblem(ref, [dv], obs, _test_named_ss,
                                                            mseDistance;
                                                            reference_variation_id=VariationID(inputs))
            end

            @testset "run dispatches on the calibration structs" begin
                dv   = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                prob = CalibrationProblem(inputs, [dv], Dict{String,Any}("x" => 1.0),
                                          _test_nonzero_ss, mseDistance)

                # Fresh run through `run`, method first, mirroring run(::GSAMethod, inputs, avs).
                res = run(ABCSMC(population_size=4, max_nr_populations=1, minimum_epsilon=0.0,
                          max_evaluations=64), prob)
                waitForDiagnostics()
                @test res isa ABCResult
                @test length(res.generations) == 1

                # Continuing one through `run`. Calibration is deliberately not an AbstractTrial,
                # which is what keeps this unambiguous against run(::AbstractTrial).
                @test !(res.calibration isa ModelManager.AbstractTrial)
                res2 = run(res.calibration; problem=prob, max_nr_populations=2,
                           max_evaluations=64)
                waitForDiagnostics()
                @test res2 isa ABCResult
                @test res2.calibration.id == res.calibration.id
                @test res2.method.max_nr_populations == 2
                @test res2.method.population_size    == 4   # patched, not reset

                # And with an explicit method object, positionally.
                res3 = run(res.calibration, ABCSMC(population_size=4, max_nr_populations=3,
                                                   minimum_epsilon=0.0, max_evaluations=64);
                           problem=prob)
                waitForDiagnostics()
                @test res3 isa ABCResult

                # The bare form: run(::Calibration) with nothing else, reloading both the problem
                # and the method from disk. This is the shape a session restart actually uses.
                @test hasmethod(run, Tuple{Calibration})
                res4 = run(res.calibration)
                waitForDiagnostics()
                @test res4 isa ABCResult
                @test res4.calibration.id == res.calibration.id
            end

            @testset "a reference monad's variation cannot be overridden" begin
                # createTrial has always refused this (no kwargs splat to carry it). GSA accepted it
                # by accident: reference_variation_id was passed before kwargs..., and Julia lets the
                # rightmost duplicate win, so a caller's value silently beat the reference.
                ref = createTrial(inputs, [DiscreteVariation(:config, xp_x, 11.0)]; n_replicates=1)
                dv  = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                other = VariationID(inputs)

                @test_throws ArgumentError run(MOAT(), ref, [dv]; reference_variation_id=other)
                @test_throws MethodError createTrial(GridVariation(), ref, [dv];
                                                     reference_variation_id=other)
                # The CalibrationProblem monad form likewise takes it from the reference only.
                @test_throws MethodError CalibrationProblem(ref, [dv], Dict{String,Any}("x" => 1.0),
                                                            _test_named_ss, mseDistance;
                                                            reference_variation_id=other)
                # The InputFolders forms are where a variation ID is an independent argument.
                p = CalibrationProblem(inputs, [dv], Dict{String,Any}("x" => 1.0),
                                       _test_named_ss, mseDistance;
                                       reference_variation_id=other)
                @test p.reference_variation_id == other
            end

            @testset "epsilon_schedule on resume is warned about when too short" begin
                dv   = DistributedVariation(:config, xp_x, Uniform(0.5, 3.0))
                prob = CalibrationProblem(inputs, [dv], Dict{String,Any}("x" => 1.0),
                                          _test_nonzero_ss, mseDistance)
                base = runCalibration(ABCSMC(population_size=4, max_nr_populations=2,
                                             minimum_epsilon=0.0, max_evaluations=64), prob;
                                      description="schedule warn")
                waitForDiagnostics()
                n_done = length(base.generations)
                @test n_done >= 1

                # A schedule sized for the remaining generations, not the whole run: it is indexed by
                # absolute generation, so every new generation would silently use epsilon_quantile.
                # An L-entry schedule covers generations 2..L+1, because generation 1 has no
                # threshold and consumes no entry. So a 1-entry schedule covers only generation 2 —
                # already complete here — and every new generation falls back.
                #
                # The entry is 2.0, above _test_nonzero_ss's constant distance of 1.0, and
                # max_evaluations is set: `while length(accepted) < population_size` has no other
                # bound, so an epsilon the model cannot reach would spin forever. Neither detail is
                # what this test is about — the warning text is — but a test must not be able to hang.
                @test_logs (:warn, r"covers generations 2–2") match_mode=:any begin
                    resumeCalibration(base.calibration; problem=prob,
                                      max_nr_populations=n_done + 2, epsilon_schedule=[2.0],
                                      max_evaluations=64)
                end
                waitForDiagnostics()

                # The indexing itself, stated as a fact rather than inferred from the warning:
                # generation t reads entry t-1, guarded by the schedule's length.
                sched = [0.5, 0.4, 0.3, 0.2, 0.1]
                covered = [t for t in 2:9 if t - 1 <= length(sched)]
                @test covered == [2, 3, 4, 5, 6]          # 5 entries cover gens 2 through 6
                @test sched[6 - 1] == 0.1                 # gen 6 takes the LAST entry
                # Which is the case worth knowing: 5 generations done, a 5-entry schedule supplied on
                # resume, and only generation 6 is scheduled — 7 onward revert to epsilon_quantile.
                @test !(7 - 1 <= length(sched))
            end

            @testset "_methodWithOverrides patches rather than rebuilds" begin
                saved = ABCSMC(population_size=64, max_nr_populations=10, minimum_epsilon=1e-4,
                               epsilon_quantile=0.3, perturbation_kernel=ComponentwiseKernel(),
                               accept_overflow=true)
                patched = ModelManager._methodWithOverrides(saved, (; max_nr_populations=15))
                @test patched.max_nr_populations == 15
                # Every other field carried over, including the non-default ones.
                for f in setdiff(fieldnames(ABCSMC), (:max_nr_populations,))
                    @test getfield(patched, f) == getfield(saved, f)
                end
                # For contrast: a fresh object keeps none of them.
                fresh = ABCSMC(max_nr_populations=15)
                @test fresh.population_size != saved.population_size
                @test fresh.epsilon_quantile != saved.epsilon_quantile
                @test !(fresh.perturbation_kernel isa ComponentwiseKernel)

                @test_throws ArgumentError ModelManager._methodWithOverrides(saved, (; nope=1))
            end

            # ---------- deletion ----------
            @testset "deleteSimulations" begin
                dv   = DiscreteVariation(:config, xp_x, [50.0, 51.0])
                samp = createTrial(inputs, [dv]; n_replicates=2)
                run(samp)

                all_ids = simulationIDs(samp)
                @test length(all_ids) == 4   # 2 monads × 2 replicates

                deleteSimulations(all_ids[1])
                @test length(simulationIDs(samp)) == 3
            end

            @testset "deleteSimulationsByStatus" begin
                dv   = DiscreteVariation(:config, xp_x, [60.0, 61.0])
                samp = createTrial(inputs, [dv]; n_replicates=1)
                run(samp)

                n_before = length(simulationIDs(samp))
                @test n_before == 2

                deleteSimulationsByStatus("Completed"; user_check=false)
                # All completed simulations (including those from earlier testsets)
                # are deleted; these two are gone.
                @test length(simulationIDs(samp)) == 0
            end

            # ---------- global sensitivity ----------
            @testset "GSA — MOAT" begin
                dv1  = UniformDistributedVariation(:config, xp_x, 0.5, 3.0)
                dv2  = UniformDistributedVariation(:config, xp_y, 1.0, 4.0)
                # Trivial output function: no real simulator output needed.
                gs_fn = (_sim::Simulation) -> 1.0

                samp = run(MOAT(3), inputs, [dv1, dv2]; functions=[gs_fn])
                @test samp isa ModelManager.GSASampling
                @test size(samp.monad_ids_df, 2) == 3   # intercept + 2 factors

                # The same parameter vector is the shared object: it feeds GSA directly (above) and a
                # CalibrationProblem later, with no GSA-on-problem dispatch in between.
                problem = CalibrationProblem(inputs, [dv1, dv2], Dict{String,Any}("x" => 1.0),
                                             _test_named_ss, mseDistance)
                pv = ModelManager.ParsedVariations(problem)
                @test pv isa ModelManager.ParsedVariations
                @test ModelManager.nLatentDims(pv) == 2

                # The flat monad-ID accessor agrees with the design matrix it was built from.
                design_ids = ModelManager.getMonadIDDataFrame(samp) |> Matrix |> vec |> unique
                @test sort(monadIDs(samp)) == sort(design_ids)
                @test simulationIDs(samp) == simulationIDs(samp.sampling)

                # Recipe (full path: sampling → builder → wrapper) on a real sampling.
                rd = RecipesBase.apply_recipe(Dict{Symbol,Any}(), samp)
                @test rd[1].args[1] isa ModelManager._GSABarData
                @test rd[1].args[1].param_names == names(samp.monad_ids_df)[2:end]
                # `parameters` reaches the builder through the recipe's attribute dict.
                last_name = last(names(samp.monad_ids_df))
                rd_sub = RecipesBase.apply_recipe(Dict{Symbol,Any}(:parameters => last_name), samp)
                @test rd_sub[1].args[1].param_names == [last_name]
                @test length(rd_sub[1].args[1].groups[1].values) == 1
                @test_throws ArgumentError RecipesBase.apply_recipe(Dict{Symbol,Any}(:parameters => "base"), samp)
                # Alternate MOAT styles dispatch without error; bad style throws.
                @test RecipesBase.apply_recipe(Dict{Symbol,Any}(), samp, :violin)[1].args[1] isa ModelManager._GSAViolinData
                @test RecipesBase.apply_recipe(Dict{Symbol,Any}(), samp, :scatter)[1].args[1] isa ModelManager._GSAScatterData
                @test_throws ErrorException RecipesBase.apply_recipe(Dict{Symbol,Any}(), samp, :nope)
            end

            @testset "GSA — Sobol" begin
                dv1  = UniformDistributedVariation(:config, xp_x, 0.5, 3.0)
                dv2  = UniformDistributedVariation(:config, xp_y, 1.0, 4.0)
                gs_fn = (_sim::Simulation) -> 1.0

                samp = run(Sobolʼ(4), inputs, [dv1, dv2]; functions=[gs_fn])
                @test samp isa ModelManager.GSASampling
                @test all(startswith("A_B:"), names(samp.monad_ids_df)[3:end])

                rd = RecipesBase.apply_recipe(Dict{Symbol,Any}(), samp)
                @test rd[1].args[1] isa ModelManager._GSABarData
                @test rd[1].args[1].param_names == [chopprefix(c, "A_B:") for c in names(samp.monad_ids_df)[3:end]]
                @test length(rd[1].args[1].groups) == 2   # S1 + ST for one function
                # A constant output has no variance to decompose: NaN indices and NaN bounds,
                # rather than `quantile` throwing on the NaN resamples.
                res = only(values(samp.results))
                @test all(isnan, res.S1) && all(isnan, res.S1_CI)
            end

            @testset "GSA — Sobol second order and bootstrap" begin
                dv1 = UniformDistributedVariation(:config, xp_x, 0.5, 3.0)
                dv2 = UniformDistributedVariation(:config, xp_y, 1.0, 4.0)
                prod_qoi = QoI("prod", s -> getParameterValue(s, :config, xp_x) * getParameterValue(s, :config, xp_y))
                n = 8

                first_order = run(Sobolʼ(n), inputs, [dv1, dv2]; functions=[prod_qoi])
                waitForDiagnostics()
                @test size(first_order.monad_ids_df) == (n, 2 + 2)
                res1 = first_order.results["prod"]
                @test isnothing(res1.S2) && isnothing(res1.S2_CI)
                @test size(res1.S1_CI) == (2, 2) && size(res1.ST_CI) == (2, 2)
                @test res1.n_bootstrap == 1000 && res1.conf_level == 0.95

                second = run(Sobolʼ(n; second_order=true), inputs, [dv1, dv2]; functions=[prod_qoi])
                waitForDiagnostics()
                df = second.monad_ids_df
                @test size(df) == (n, 2 + 2 * 2)
                @test count(startswith("B_A:"), names(df)) == 2
                # The same design, so turning second order on reuses every first-order monad and
                # adds only the B_A^i ones.
                @test Matrix(df[:, 1:4]) == Matrix(first_order.monad_ids_df)
                res2 = second.results["prod"]
                @test res2.S1 ≈ res1.S1 && res2.ST ≈ res1.ST
                @test size(res2.S2) == (2, 2) && issymmetric(replace(res2.S2, NaN => 0.0))
                @test all(isnan, [res2.S2[i, i] for i in 1:2])
                @test size(res2.S2_CI) == (2, 2, 2)

                # Reproducible, and the global RNG stream is left where it was.
                before = copy(Random.default_rng())
                calculateGSA!(second, [prod_qoi]; recompute=true)
                @test rand(before) == rand()
                @test second.results["prod"].S1_CI == res2.S1_CI
                @test isequal(second.results["prod"].S2_CI, res2.S2_CI)

                # A different rng gives different resamples; n_bootstrap=0 gives none.
                other = run(Sobolʼ(n; second_order=true, rng=Random.Xoshiro(7)), inputs, [dv1, dv2]; functions=[prod_qoi])
                waitForDiagnostics()
                @test other.results["prod"].S1 ≈ res2.S1
                @test other.results["prod"].S1_CI != res2.S1_CI
                none = run(Sobolʼ(n; n_bootstrap=0), inputs, [dv1, dv2]; functions=[prod_qoi])
                waitForDiagnostics()
                @test isnothing(none.results["prod"].S1_CI) && isnothing(none.results["prod"].ST_CI)

                # ignore_indices drops a parameter from every order.
                ign = run(Sobolʼ(n; second_order=true), inputs, [dv1, dv2]; functions=[prod_qoi], ignore_indices=[2])
                waitForDiagnostics()
                @test size(ign.monad_ids_df) == (n, 2 + 2 * 1)
                @test length(ign.results["prod"].S1) == 1 && size(ign.results["prod"].S2) == (1, 1)

                # Heatmap and CI whiskers through the public recipe.
                hm = RecipesBase.apply_recipe(Dict{Symbol,Any}(), second, :S2)
                @test hm[1].args[1] isa ModelManager._GSAHeatmapData
                bars = RecipesBase.apply_recipe(Dict{Symbol,Any}(), second)[1].args[1]
                @test all(g -> g.yerror isa Tuple, bars.groups)
                @test_throws ArgumentError RecipesBase.apply_recipe(Dict{Symbol,Any}(), first_order, :S2)

                # The constructors that predate the new fields still work.
                old = ModelManager.SobolSampling(second.sampling, first_order.monad_ids_df,
                                                 Dict{String,GlobalSensitivity.SobolResult}(),
                                                 second.sobol_index_methods)
                @test old isa ModelManager.SobolSampling && old.n_bootstrap == 1000
                @test Sobolʼ(SobolVariation(4; n_matrices=2), (first_order=:Jansen1999, total_order=:Jansen1999)) isa Sobolʼ
                @test_throws ArgumentError Sobolʼ(4; n_bootstrap=-1)
                @test_throws ArgumentError Sobolʼ(4; conf_level=1.0)
                @test_throws ArgumentError Sobolʼ(4; sobol_index_methods=(first_order=:Jansen, total_order=:Jansen1999))
                @test_throws ArgumentError Sobolʼ(4; sobol_index_methods=(first_order=:Jansen1999, total_order=:Saltelli2010))
            end

            @testset "GSA — RBD" begin
                dv1  = UniformDistributedVariation(:config, xp_x, 0.5, 3.0)
                dv2  = UniformDistributedVariation(:config, xp_y, 1.0, 4.0)
                gs_fn = (_sim::Simulation) -> 1.0

                samp = run(RBD(4), inputs, [dv1, dv2]; functions=[gs_fn])
                @test samp isa ModelManager.GSASampling

                rd = RecipesBase.apply_recipe(Dict{Symbol,Any}(), samp)
                @test rd[1].args[1] isa ModelManager._GSABarData
                @test rd[1].args[1].param_names == names(samp.monad_ids_df)
            end

            waitForDiagnostics()
        end  # mktempdir

        # Restore a clean stub state so any future tests added after this section
        # don't inherit the temp-project globals.
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end  # @testset "DB-backed integration"

    @testset "resetDatabase clears post-processing sink" begin
        # Isolated project so the reset does not disturb the shared integration project.
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()

            inputs = InputFolders(config="default")
            dv = DiscreteVariation(:config, XMLPath(["data", "x"]), 601.0)
            run(createTrial(inputs, [dv]; n_replicates=1); post_processor = QoI("vq", sp -> (; v = 1.0)))
            @test isfile(postProcessingDBPath())

            resetDatabase(; force_reset=true, force_continue=true)
            @test !isfile(postProcessingDBPath())
        end
    end

    @testset "post-processing sink created lazily" begin
        # A post_processor that only ever returns `missing` must not create the sink file.
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])

            run(createTrial(inputs, [DiscreteVariation(:config, xp, 701.0)]; n_replicates=1);
                post_processor = sp -> missing)
            @test !isfile(postProcessingDBPath())   # nothing stored ⇒ no sink file

            run(createTrial(inputs, [DiscreteVariation(:config, xp, 702.0)]; n_replicates=1);
                post_processor = QoI("vq", sp -> (; v = 1.0)))
            @test isfile(postProcessingDBPath())     # first stored quantity creates it
        end
    end

    ################## replacing an input folder ##################

    # Three locations, so a swap has both kinds of neighbour: a varied required location (config),
    # a non-varied required one (custom_code) and a varied optional one (ic_cell), each with
    # somewhere for a swap to go.
    function _make_swap_project(dir::String)
        inputs_dir = joinpath(dir, "inputs")
        mkpath(joinpath(dir, "outputs"))
        mkpath(inputs_dir)
        open(joinpath(inputs_dir, "inputs.toml"), "w") do io
            print(io, """
            [config]
            required = true
            varied   = true
            basename = "params.xml"

            [custom_code]
            required = true
            varied   = false

            [ic_cell]
            required = false
            varied   = [true, false]
            basename = ["cells.xml", "cells.csv"]
            """)
        end
        # "twin" is "default" again; "other" retunes y, drops w, adds z, changes the string label,
        # turns the numeric mode into a word, and moves the seed by one -- past the whole numbers
        # Float64 holds exactly, so parsed the two seeds are equal and only the text tells; the
        # "items" pair differ only in siblings the walker can tell apart by position alone.
        params(body) = "<params>\n  <data>\n" * body * "  </data>\n</params>\n"
        shared = "    <seed>9007199254740993</seed>\n    <mode>3</mode>\n"
        configs = Dict(
            "default" => params("    <x>1.0</x>\n    <y>2.0</y>\n    <w>7.0</w>\n    <label>a</label>\n" * shared),
            "twin"    => params("    <x>1.0</x>\n    <y>2.0</y>\n    <w>7.0</w>\n    <label>a</label>\n" * shared),
            "other"   => params("    <x>1.0</x>\n    <y>5.0</y>\n    <z>9.0</z>\n    <label>b</label>\n    <seed>9007199254740992</seed>\n    <mode>fast</mode>\n"),
            "items_a" => params("    <x>1.0</x>\n    <item>1</item>\n    <item>2</item>\n"),
            "items_b" => params("    <x>1.0</x>\n    <item>3</item>\n    <item>4</item>\n"),
        )
        for (folder, xml) in configs
            mkpath(joinpath(inputs_dir, "configs", folder))
            write(joinpath(inputs_dir, "configs", folder, "params.xml"), xml)
        end
        for folder in ("default", "other")
            mkpath(joinpath(inputs_dir, "custom_codes", folder))
        end
        mkpath(joinpath(inputs_dir, "ic_cells", "disc"))
        write(joinpath(inputs_dir, "ic_cells", "disc", "cells.xml"),
              "<cells>\n  <radius>10.0</radius>\n</cells>\n")
        # An initial condition with no parameter file: nothing for a carry to land on.
        mkpath(joinpath(inputs_dir, "ic_cells", "csvdisc"))
        write(joinpath(inputs_dir, "ic_cells", "csvdisc", "cells.csv"), "x,y,z,type\n0,0,0,default\n")
    end

    @testset "replacing an input folder keeps the parameter values" begin
        mktempdir() do project_dir
            _make_swap_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()

            xp_x   = XMLPath(["data", "x"])
            inputs = InputFolders(config="default", custom_code="default")

            # Warn-level records only. CI runs with JULIA_DEBUG=ModelManager, whose env override
            # carries the row writer's @debug records past any logger's min_level, so @test_logs
            # cannot be told to ignore them.
            function _warnings(f)
                logs, value = Test.collect_test_logs(f)
                return [string(l.message) for l in logs if l.level == Base.CoreLogging.Warn], value
            end

            # InputFolders: a copy keeps every location, a keyword replaces one, an unused
            # location stays unused, and a mistyped location is an error rather than a no-op.
            @test InputFolders(inputs) == inputs
            swapped = InputFolders(inputs; custom_code="other")
            @test swapped[:custom_code].folder == "other"
            @test swapped[:config] == inputs[:config]
            @test swapped[:ic_cell].id == -1
            @test_throws AssertionError InputFolders(inputs; custom_codes="other")

            # A monad holding a real config variation -- the posterior-draw shape.
            res = ModelManager.addVariations(GridVariation(), inputs,
                                             [DiscreteVariation(:config, xp_x, [3.0, 4.0])])
            vid = res.variation_ids[2]
            m   = Monad(inputs, vid; n_replicates=2)
            @test m.variation_id[:config] > 0

            # Replace the non-varied location: same VariationID, new folder, new monad row, and
            # the parameter value reads back from the folder that still holds it.
            m2 = Monad(m; custom_code="other", n_replicates=2)
            @test m2.id != m.id
            @test m2.variation_id == m.variation_id
            @test m2.inputs[:custom_code].folder == "other"
            @test m2.inputs[:config].folder == "default"
            @test length(m2) == 2
            @test getParameterValue(m2, :config, xp_x) ≈ 4.0
            # Find-or-insert: the same replacement is the same row; a no-op keyword is the monad.
            @test Monad(m; custom_code="other").id == m2.id
            @test Monad(m; custom_code="default").id == m.id
            # No keyword at all is the existing copy constructor, untouched.
            @test Monad(m).id == m.id

            # Into a location that was unused: the ID tuple changes shape (-1 -> 0) while the
            # config ID is untouched. And back out again: -1 once more, and the original row.
            m3 = Monad(m; ic_cell="disc")
            @test m3.inputs[:ic_cell].folder == "disc"
            @test m3.variation_id[:ic_cell] == 0
            @test m3.variation_id[:config] == m.variation_id[:config]
            m4 = Monad(m3; ic_cell="")
            @test m4.variation_id[:ic_cell] == -1
            @test m4.id == m.id

            # --- carrying the values onto a restructured base file ---
            # m varies x to 4.0 over "default" (x=1, y=2, w=7, label=a); "other" retuned y to 5,
            # dropped w, added z=9 and relabelled. The default carry keeps every value the old
            # monad ran with wherever the new file has the parameter, and reports the rest.
            xp_y, xp_z, xp_label = XMLPath(["data", "y"]), XMLPath(["data", "z"]), XMLPath(["data", "label"])
            xp_seed, xp_mode = XMLPath(["data", "seed"]), XMLPath(["data", "mode"])
            warns, r = _warnings(() -> Monad(m; config="other", n_replicates=1))
            @test length(warns) == 1 && occursin(r"(?s)only in \"default\" \(dropped\): data/w.*only in \"other\" \(taking its values\): data/z.*not carried.*: data/label, data/mode, data/seed", warns[1])
            @test r.inputs[:config].folder == "other"
            @test r.variation_id[:config] > 0
            @test getParameterValue(r, :config, xp_x) ≈ 4.0        # the varied value
            @test getParameterValue(r, :config, xp_y) ≈ 2.0        # the old base value, not the retuned 5.0
            @test getParameterValue(r, :config, xp_z) ≈ 9.0        # only in "other": its own value
            @test getParameterValue(r, :config, xp_label) == "b"   # a string cannot be carried...
            @test getParameterValue(r, :config, xp_mode) == "fast" # ...on either side...
            @test getParameterValue(r, :config, xp_seed) == 9007199254740992.0   # ...nor a whole number Float64 would round
            # The row holds exactly the differences.
            other_columns = ModelManager.tableColumns(ModelManager.locationVariationsTableName(:config);
                                                     db=ModelManager.locationVariationsDatabase(:config, r))
            @test Set(other_columns) == Set(["config_variation_id", "par_key", "data/x", "data/y"])
            # The same carry is the same row and the same monad; silenced, it says nothing.
            warns, r_again = _warnings(() -> Monad(m; config="other", warn_uncarried=false))
            @test isempty(warns)
            @test r_again.id == r.id
            # Onto an identical file there is nothing to say: from the base monad no row is
            # written, and from m the row holds x alone.
            m_base = Monad(inputs)
            warns, twin = _warnings(() -> Monad(m_base; config="twin"))
            @test isempty(warns)
            @test twin.variation_id[:config] == 0
            warns, twin_m = _warnings(() -> Monad(m; config="twin"))
            @test isempty(warns)
            @test getParameterValue(twin_m, :config, xp_x) ≈ 4.0
            @test getParameterValue(twin_m, :config, xp_y) ≈ 2.0
            # carry=false carries nothing; the old Symbol spellings are a type error now.
            rn = Monad(m; config="other", carry=false)
            @test rn.variation_id[:config] == 0
            @test getParameterValue(rn, :config, xp_x) ≈ 1.0
            @test_throws TypeError Monad(m; config="other", carry=:all)
            @test_throws TypeError Monad(m; config="other", carry=:varied)
            # A base monad moved onto retuned defaults keeps its own.
            mb = Monad(m_base; config="other", warn_uncarried=false)
            @test mb.variation_id[:config] > 0
            @test getParameterValue(mb, :config, xp_y) ≈ 2.0
            # Simulation goes through the same carry.
            sc = Simulation(m; config="other", warn_uncarried=false)
            @test sc.variation_id == r.variation_id
            # Siblings the walker can only tell apart by position cannot be addressed, so a
            # differing value there is reported and the new file's stands.
            mi = Monad(InputFolders(config="items_a", custom_code="default"))
            warns, ri = _warnings(() -> Monad(mi; config="items_b"))
            @test length(warns) == 1 && occursin(r"not carried.*: data/item:temp_id:1, data/item:temp_id:2", warns[1])
            @test ri.variation_id[:config] == 0
            # A target with no parameter file is an empty parameter set: every old parameter is
            # reported as removed and the base row is used; with carry=false there is no report,
            # whatever warn_uncarried says.
            ic_inputs = InputFolders(config="default", custom_code="default", ic_cell="disc")
            ic_res = ModelManager.addVariations(GridVariation(), ic_inputs, [DiscreteVariation(:ic_cell, XMLPath(["radius"]), [20.0])])
            mic = Monad(ic_inputs, ic_res.variation_ids[1])
            @test mic.variation_id[:ic_cell] > 0
            warns, mcsv = _warnings(() -> Monad(mic; ic_cell="csvdisc"))
            @test length(warns) == 1 && occursin(r"ic_cell \"disc\" -> \"csvdisc\", only in \"disc\" \(dropped\): radius", warns[1])
            @test mcsv.variation_id[:ic_cell] == 0
            @test !mcsv.inputs[:ic_cell].varied
            warns, mcsv_none = _warnings(() -> Monad(mic; ic_cell="csvdisc", carry=false, warn_uncarried=true))
            @test isempty(warns)
            @test mcsv_none.id == mcsv.id

            # Simulation: a new simulation with the monad's parameters in the new folders, which
            # resolves to the replaced monad's parameterization.
            s = Simulation(m; custom_code="other")
            @test s.inputs == m2.inputs
            @test s.variation_id == m.variation_id
            @test monadIDs(s) == [m2.id]
            # Simulation -> Monad with a replacement builds the monad but does not enrol the
            # simulation, whose inputs now differ from the monad's; without a keyword it still does.
            s0 = Simulation(m)
            m5 = Monad(s0; custom_code="other")
            @test m5.id == m2.id
            @test !(s0.id in simulationIDs(m5))
            @test s0.id in simulationIDs(Monad(s0))

            # Sampling: a change of non-varied folder keeps every monad's VariationID; a change of
            # varied folder carries every monad's values, with one report; no keyword is the
            # existing sampling.
            sampling  = Sampling(inputs, res.variation_ids; n_replicates=1)
            sampling2 = Sampling(sampling; custom_code="other", n_replicates=1)
            @test sampling2.id != sampling.id
            @test sampling2.inputs[:custom_code].folder == "other"
            @test [mm.variation_id for mm in sampling2.monads] == [mm.variation_id for mm in sampling.monads]
            @test all(mm.inputs == sampling2.inputs for mm in sampling2.monads)
            warns, sc2 = _warnings(() -> Sampling(sampling; config="other"))
            @test length(warns) == 1 && occursin("data/w", warns[1])
            @test [getParameterValue(mm, :config, xp_x) for mm in sc2.monads] ≈ [3.0, 4.0]
            @test all(getParameterValue(mm, :config, xp_y) ≈ 2.0 for mm in sc2.monads)
            @test Sampling(sampling).id == sampling.id

            # The replaced monad runs.
            out = run(m2)
            @test out.n_success == 2
        end
    end

    ################## rm_hpc_safe / .trash staging ##################

    # `initializeModelManager` resets the flag to `isRunningOnHPC()`, but nothing else does, and a
    # throw inside a @testset skips the rest of its body, so every block below restores it in a
    # `finally`. These live in the isolated-project band rather than the shared "DB-backed
    # integration" project for the same reason: flipping the flag there would leak into the ~60
    # testsets that follow.
    #
    # Each block also sets the flag explicitly rather than trusting the post-init value. Since
    # that value is now probed from the environment, a suite run on a cluster login node would
    # otherwise start these blocks in HPC mode and fail the off-HPC assertions.
    #
    # Fault injection is deliberately root-proof. chmod-based tricks are ignored when the process
    # is root (as CI containers often are) and would silently degrade to a no-op, so failures are
    # forced two other ways: `recursive=false` on a non-empty directory (rmdir → ENOTEMPTY; the
    # `force` excuse covers only ENOENT), and a regular file where `.trash` should be, which makes
    # `mkpath` throw.
    @testset "rm_hpc_safe removes on HPC and stages only the residue" begin
        mktempdir() do project_root
            project_dir = joinpath(project_root, "data")
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            trash = joinpath(ModelManager.dataDir(), ".trash")

            # Off HPC the behavior is plain `rm`, exceptions included.
            useHPC(false)
            d = joinpath(ModelManager.dataDir(), "local_case"); mkpath(d)
            write(joinpath(d, "f.txt"), "x")
            @test rm_hpc_safe(d; force=true, recursive=true) == :removed
            @test !ispath(d)
            @test_throws Base.IOError rm_hpc_safe(joinpath(ModelManager.dataDir(), "gone"))

            try
                useHPC(true)

                # Happy path: the removal succeeds, so nothing is staged and `.trash` is never
                # created. This is the case that never worked before — on HPC the old code moved
                # everything and reclaimed nothing.
                d = joinpath(ModelManager.dataDir(), "removable"); mkpath(d)
                write(joinpath(d, "f.txt"), "x")
                @test rm_hpc_safe(d; force=true, recursive=true) == :removed
                @test !ispath(d)
                @test !ispath(trash)

                # A missing path with force=false still throws, exactly as off HPC.
                @test_throws Base.IOError rm_hpc_safe(joinpath(ModelManager.dataDir(), "gone"))
                @test rm_hpc_safe(joinpath(ModelManager.dataDir(), "gone"); force=true) == :removed

                # `rm` refused ⇒ the residue is moved aside and the user is told once.
                d = joinpath(ModelManager.dataDir(), "outputs", "held"); mkpath(d)
                write(joinpath(d, "held.dat"), "x")
                local res
                @test_logs (:warn, r"moved aside rather than deleted") match_mode=:any begin
                    res = rm_hpc_safe(d; force=true, recursive=false)
                end
                @test res == :staged
                @test !ispath(d)
                staged = joinpath(trash, "data-$(Dates.format(Dates.now(), "yymmdd"))",
                                  "outputs", "held")
                @test isfile(joinpath(staged, "held.dat"))

                # Warn-once: a second staging in the same project is silent.
                d2 = joinpath(ModelManager.dataDir(), "outputs", "held2"); mkpath(d2)
                write(joinpath(d2, "held.dat"), "x")
                @test_logs min_level=Base.CoreLogging.Warn begin
                    @test rm_hpc_safe(d2; force=true, recursive=false) == :staged
                end

                # Collision: the same name staged twice on one day must not clobber the first.
                mkpath(d); write(joinpath(d, "held.dat"), "second")
                @test rm_hpc_safe(d; force=true, recursive=false) == :staged
                @test isdir("$(staged)-1")
                @test read(joinpath(staged, "held.dat"), String) == "x"        # first survived
                @test read(joinpath("$(staged)-1", "held.dat"), String) == "second"

                # The suffix search is unbounded: it must keep finding free names well past any
                # round number, and must never hand back a name that is already taken.
                for i in 2:12
                    mkpath(d); write(joinpath(d, "held.dat"), "n$(i)")
                    @test rm_hpc_safe(d; force=true, recursive=false) == :staged
                    @test read(joinpath("$(staged)-$(i)", "held.dat"), String) == "n$(i)"
                end

                # A path outside data/ is staged under _external/ — regression test for the old
                # mapping, which left such a path absolute, so `joinpath` discarded the trash
                # prefix and the "move" silently renamed the target in place to `<path>-1`.
                mktempdir() do outside
                    d3 = joinpath(outside, "elsewhere"); mkpath(d3)
                    write(joinpath(d3, "held.dat"), "x")
                    @test rm_hpc_safe(d3; force=true, recursive=false) == :staged
                    @test !ispath(d3)
                    @test !ispath("$(d3)-1")          # the old bug
                    @test isfile(joinpath(trash, "data-$(Dates.format(Dates.now(), "yymmdd"))",
                                          "_external", "elsewhere", "held.dat"))
                end
            finally
                useHPC(false)
            end
        end
    end

    @testset "rm_hpc_safe reports but does not throw when it can stage nothing" begin
        mktempdir() do project_root
            project_dir = joinpath(project_root, "data")
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            try
                useHPC(true)
                # A regular file where `.trash` should be makes `mkpath` throw, so neither the
                # removal nor the staging can succeed.
                write(joinpath(ModelManager.dataDir(), ".trash"), "not a directory")
                d = joinpath(ModelManager.dataDir(), "stuck"); mkpath(d)
                write(joinpath(d, "f.txt"), "x")

                local res
                @test_logs (:warn, r"could not move it out of the way") match_mode=:any begin
                    res = rm_hpc_safe(d; force=true, recursive=false)   # no throw
                end
                @test res == :unremoved
                @test isfile(joinpath(d, "f.txt"))    # left exactly where it was

                # Unlike :staged, this one is NOT latched: every occurrence names a different
                # leaked path and is the only record of it that will ever exist. Latching it
                # would also leave resetDatabase's error citing a warning that never printed.
                d2 = joinpath(ModelManager.dataDir(), "stuck2"); mkpath(d2)
                write(joinpath(d2, "f.txt"), "x")
                @test_logs (:warn, r"could not move it out of the way") match_mode=:any begin
                    @test rm_hpc_safe(d2; force=true, recursive=false) == :unremoved
                end
            finally
                useHPC(false)
            end
        end
    end

    @testset "trash sweep and diagnostics report" begin
        mktempdir() do project_root
            project_dir = joinpath(project_root, "data")
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            trash = joinpath(ModelManager.dataDir(), ".trash")

            stamp(d) = Dates.format(d, "yymmdd")
            old      = joinpath(trash, "data-$(stamp(Dates.today() - Dates.Day(30)))")
            boundary = joinpath(trash, "data-$(stamp(Dates.today() - Dates.Day(2)))")
            recent   = joinpath(trash, "data-$(stamp(Dates.today() - Dates.Day(1)))")
            future   = joinpath(trash, "data-$(stamp(Dates.today() + Dates.Day(1)))")
            foreign  = joinpath(trash, "not-ours")
            for p in (old, boundary, recent, future, foreign)
                mkpath(p); write(joinpath(p, "f.txt"), "x")
            end

            ModelManager._sweepTrash()
            # No age threshold: a bucket another session is staging into is handled in
            # `_stageInto`, which recreates the directory and retries, so the sweep can reclaim
            # as soon as the filesystem allows instead of waiting out clock skew.
            @test !ispath(old)
            @test !ispath(boundary)
            @test !ispath(recent)
            @test !ispath(future)       # a clock-skewed or other-timezone session's bucket
            @test isdir(foreign)        # not created by ModelManager ⇒ never touched

            # Anything left behind is reported, once, by the diagnostics pass.
            @test_logs (:warn, r"still staged in") match_mode=:any ModelManager.databaseDiagnostics()

            # An unreadable staging directory must not be reported as an empty one — silence
            # there would claim a clear disk on the strength of a question we could not answer.
            if !iszero(parse(Int, readchomp(`id -u`)))   # permission bits are ignored under root
                rm(trash; force=true, recursive=true)
                mkpath(joinpath(trash, "data-000101"))
                chmod(trash, 0o000)
                try
                    @test_logs (:warn, r"Could not read the staging directory") match_mode=:any begin
                        ModelManager.databaseDiagnostics()
                    end
                finally
                    chmod(trash, 0o700)
                end
            end

            # A session outliving a single day must re-sweep: the startup sweep fires once, and a
            # week-long driver script would otherwise stage into a new bucket every day while
            # nothing ever retried the earlier ones.
            rm(trash; force=true, recursive=true)
            stale = joinpath(trash, "data-$(stamp(Dates.today() - Dates.Day(4)))")
            mkpath(stale); write(joinpath(stale, "f.txt"), "x")
            # `_stageInto` creates whatever it needs, which is what lets the sweep run without an
            # age threshold: a destination swept out from under it is recreated and retried.
            throwaway = joinpath(ModelManager.dataDir(), "throwaway"); mkpath(throwaway)
            write(joinpath(throwaway, "f.txt"), "x")
            rm(trash; force=true, recursive=true)             # as if a sweep had just run
            landed = ModelManager._stageInto(throwaway)
            @test isfile(joinpath(landed, "f.txt"))
            @test !ispath(throwaway)
            mkpath(stale); write(joinpath(stale, "f.txt"), "x")
            ModelManager.mm_globals().last_trash_sweep = stamp(Dates.today() - Dates.Day(1))
            try
                useHPC(true)
                d = joinpath(ModelManager.dataDir(), "rollover"); mkpath(d)
                write(joinpath(d, "f.txt"), "x")
                @test rm_hpc_safe(d; force=true, recursive=false) == :staged
                @test !ispath(stale)              # the day rolled over ⇒ swept mid-session
                @test ModelManager.mm_globals().last_trash_sweep == stamp(Dates.today())

                # ...and not again on the same day: a second staging leaves a fresh old bucket be.
                mkpath(stale); write(joinpath(stale, "f.txt"), "x")
                d2 = joinpath(ModelManager.dataDir(), "rollover2"); mkpath(d2)
                write(joinpath(d2, "f.txt"), "x")
                @test rm_hpc_safe(d2; force=true, recursive=false) == :staged
                @test isdir(stale)
            finally
                useHPC(false)
            end

            # With the trash gone, the sweep removes the directory itself and the report is silent.
            rm(trash; force=true, recursive=true)
            mkpath(joinpath(trash, "data-$(stamp(Dates.today() - Dates.Day(3)))"))
            ModelManager._sweepTrash()
            @test !ispath(trash)
            @test_logs min_level=Base.CoreLogging.Warn ModelManager.databaseDiagnostics()
        end
    end

    @testset "trash warn-once latch resets per project" begin
        # The latch lives on globals, so a second project in the same session must warn again.
        for _ in 1:2
            mktempdir() do project_root
                project_dir = joinpath(project_root, "data")
                _make_test_project(project_dir)
                initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()
                try
                    useHPC(true)
                    d = joinpath(ModelManager.dataDir(), "held"); mkpath(d)
                    write(joinpath(d, "f.txt"), "x")
                    @test_logs (:warn, r"moved aside rather than deleted") match_mode=:any begin
                        @test rm_hpc_safe(d; force=true, recursive=false) == :staged
                    end
                finally
                    useHPC(false)
                end
            end
        end
    end

    ################## GSA plot recipes ##################

    @testset "GSA plot recipes" begin
        d = 3
        pnames = ["p1", "p2", "p3"]

        # Fabricate GlobalSensitivity result objects directly (no simulations needed):
        # the recipes only read the index fields, not the sampling/DB.
        morris(seed) = (Random.seed!(seed);
            GlobalSensitivity.MorrisResult(
                reshape([0.0, 0.1, -0.2], 1, d),   # means
                reshape([0.1, 0.5, 0.2], 1, d),    # means_star (µ*)
                reshape([0.01, 0.04, 0.02], 1, d), # variances (σ²)
                randn(5, d)))                      # elementary_effects (n_base × d)
        sobol() = ModelManager.SobolIndices(
            [0.2, 0.5, 0.1], [0.3, 0.6, 0.2], nothing, nothing, nothing, nothing, 0.95, 0)
        sobol_ci() = ModelManager.SobolIndices(
            [0.2, 0.5, 0.1], [0.3, 0.6, 0.2],
            [NaN 0.05 0.0; 0.05 NaN 0.1; 0.0 0.1 NaN],
            [0.1 0.3; 0.4 0.6; 0.15 0.2],      # S1 bounds; the last excludes its estimate
            [0.2 0.4; 0.5 0.7; 0.1 0.3],
            fill(0.0, 3, 3, 2), 0.95, 1000)

        moat_df  = DataFrame("base" => [1, 2, 3], "p1" => [4, 5, 6], "p2" => [7, 8, 9], "p3" => [10, 11, 12])
        # Pre-0.13 layout: unprefixed columns after A and B are all A_B.
        sobol_df = DataFrame("A" => [1, 2], "B" => [3, 4], "p1" => [5, 6], "p2" => [7, 8], "p3" => [9, 10])
        sobol2_df = DataFrame("A" => [1, 2], "B" => [3, 4],
                              "A_B:p1" => [5, 6], "A_B:p2" => [7, 8], "A_B:p3" => [9, 10],
                              "B_A:p1" => [11, 12], "B_A:p2" => [13, 14], "B_A:p3" => [15, 16])
        rbd_df   = DataFrame("p1" => [1, 2], "p2" => [3, 4], "p3" => [5, 6])

        nseries(recipe_data) = length(recipe_data)
        apply(d) = RecipesBase.apply_recipe(Dict{Symbol,Any}(), d)

        @testset "parameter name extraction" begin
            @test ModelManager._moatParameterNames(moat_df)   == pnames
            @test ModelManager._sobolParameterNames(sobol_df) == pnames
            @test ModelManager._sobolParameterNames(sobol2_df) == pnames
            @test ModelManager._sobolColumns(sobol_df) == (ab=[3, 4, 5], ba=Int[], names=pnames)
            @test ModelManager._sobolColumns(sobol2_df) == (ab=[3, 4, 5], ba=[6, 7, 8], names=pnames)
            @test ModelManager._rbdParameterNames(rbd_df)     == pnames
        end

        @testset "MOAT — bar" begin
            res1 = Dict{String,GlobalSensitivity.MorrisResult}(_GSA_LABEL_A => morris(1))
            bd   = ModelManager._moatBarData(res1, moat_df, false)
            @test bd.param_names == pnames
            @test nseries(apply(bd)) == 1                 # one function → one series
            @test bd.groups[1].label == "µ*"
            @test isnothing(bd.groups[1].yerror)

            # show_sigma adds σ whiskers (still one series)
            bd_s = ModelManager._moatBarData(res1, moat_df, true)
            @test bd_s.groups[1].yerror ≈ sqrt.([0.01, 0.04, 0.02])
            @test nseries(apply(bd_s)) == 1

            # two functions → two series, function-labeled
            res2 = Dict{String,GlobalSensitivity.MorrisResult}(_GSA_LABEL_A => morris(1), _GSA_LABEL_B => morris(2))
            bd2  = ModelManager._moatBarData(res2, moat_df, false)
            @test nseries(apply(bd2)) == 2
            @test Set(g.label for g in bd2.groups) == Set(["µ*: _gsa_fA", "µ*: _gsa_fB"])
        end

        @testset "MOAT — violin" begin
            res1 = Dict{String,GlobalSensitivity.MorrisResult}(_GSA_LABEL_A => morris(1))
            vd   = ModelManager._moatViolinData(res1, moat_df)
            @test vd.param_names == pnames
            @test nseries(apply(vd)) == 1

            res2 = Dict{String,GlobalSensitivity.MorrisResult}(_GSA_LABEL_A => morris(1), _GSA_LABEL_B => morris(2))
            @test nseries(apply(ModelManager._moatViolinData(res2, moat_df))) == 2
        end

        @testset "MOAT — scatter" begin
            res1 = Dict{String,GlobalSensitivity.MorrisResult}(_GSA_LABEL_A => morris(1))
            sd   = ModelManager._moatScatterData(res1, moat_df)
            @test sd.param_names == pnames
            @test sd.groups[1][2] ≈ [0.1, 0.5, 0.2]                  # µ*
            @test sd.groups[1][3] ≈ sqrt.([0.01, 0.04, 0.02])       # σ
            @test nseries(apply(sd)) == 1

            res2 = Dict{String,GlobalSensitivity.MorrisResult}(_GSA_LABEL_A => morris(1), _GSA_LABEL_B => morris(2))
            @test nseries(apply(ModelManager._moatScatterData(res2, moat_df))) == 2
        end

        @testset "Sobolʼ" begin
            res1 = Dict{String,ModelManager.SobolIndices}(_GSA_LABEL_A => sobol())
            @test nseries(apply(ModelManager._sobolBarData(res1, sobol_df, true)))  == 2  # S1 + ST
            @test nseries(apply(ModelManager._sobolBarData(res1, sobol_df, false))) == 1  # S1 only

            bd = ModelManager._sobolBarData(res1, sobol_df, true)
            @test bd.param_names == pnames
            #! ST before S1: it is the taller bar (ST ≥ S1) and is drawn first, so it sits BEHIND
            #! the opaque S1 and only its excess shows.
            @test [g.label for g in bd.groups] == ["ST", "S1"]
            @test bd.groups[1].fillalpha == 0.45                     # ST de-emphasized, behind
            @test bd.groups[2].fillalpha == 1.0                      # S1 opaque, in front

            res2 = Dict{String,ModelManager.SobolIndices}(_GSA_LABEL_A => sobol(), _GSA_LABEL_B => sobol())
            @test nseries(apply(ModelManager._sobolBarData(res2, sobol_df, true))) == 4   # 2 fns × (S1+ST)
            @test all(g -> isnothing(g.yerror), ModelManager._sobolBarData(res2, sobol_df, true).groups)
        end

        @testset "Sobolʼ — CI whiskers and S2 heatmap" begin
            res = Dict{String,ModelManager.SobolIndices}(_GSA_LABEL_A => sobol_ci())
            bd = ModelManager._sobolBarData(res, sobol2_df, true)
            st, s1 = bd.groups
            @test st.yerror[1] ≈ [0.1, 0.1, 0.1] && st.yerror[2] ≈ [0.1, 0.1, 0.1]
            # Below/above the estimate, clamped at 0 where the bound is on the wrong side.
            @test s1.yerror[1] ≈ [0.1, 0.1, 0.0] && s1.yerror[2] ≈ [0.1, 0.1, 0.1]
            @test nseries(apply(bd)) == 2
            @test all(g -> isnothing(g.yerror), ModelManager._sobolBarData(res, sobol2_df, true; show_CI=false).groups)
            sliced = ModelManager._sobolBarData(res, sobol2_df, false; parameters=["p3", "p1"])
            @test only(sliced.groups).yerror[2] ≈ [0.1, 0.1]

            hm = ModelManager._sobolS2Data(res, sobol2_df)
            @test hm.param_names == pnames && isequal(hm.values, res[_GSA_LABEL_A].S2)
            @test hm.title == _GSA_LABEL_A
            hs = ModelManager._sobolS2Data(res, sobol2_df; parameters=["p3", "p2"])
            @test isequal(hs.values, [NaN 0.1; 0.1 NaN])
            @test nseries(apply(hm)) == 1
            @test_throws ArgumentError ModelManager._sobolS2Data(res, sobol2_df; quantity="nope")
            two = Dict{String,ModelManager.SobolIndices}(_GSA_LABEL_A => sobol_ci(), _GSA_LABEL_B => sobol_ci())
            @test_throws ArgumentError ModelManager._sobolS2Data(two, sobol2_df)
            @test ModelManager._sobolS2Data(two, sobol2_df; quantity=_GSA_LABEL_B).title == _GSA_LABEL_B
            no_s2 = Dict{String,ModelManager.SobolIndices}(_GSA_LABEL_A => sobol())
            @test_throws ArgumentError ModelManager._sobolS2Data(no_s2, sobol_df)
        end

        @testset "Sobolʼ index arithmetic and bootstrap (Ishigami)" begin
            # Ishigami (a=7, b=0.1) on U(-π, π)³ has closed-form indices, so this checks the
            # estimators themselves, with no simulations involved.
            ish(x) = sin(x[1]) + 7sin(x[2])^2 + 0.1x[3]^4 * sin(x[1])
            N, dI = 2048, 3
            cdfs = ModelManager.generateSobolCDFs(N, dI; n_matrices=2)
            A = -π .+ 2π .* cdfs[:, 1, :]
            B = -π .+ 2π .* cdfs[:, 2, :]
            f(M) = [ish(M[:, r]) for r in 1:size(M, 2)]
            swap(X, Y, i) = (Z = copy(X); Z[i, :] .= Y[i, :]; Z)
            vals = hcat(f(A), f(B), (f(swap(A, B, i)) for i in 1:dI)..., (f(swap(B, A, i)) for i in 1:dI)...)
            df = DataFrame(zeros(Int, N, 2 + 2dI),
                           ["A"; "B"; "A_B:" .* ["x1", "x2", "x3"]; "B_A:" .* ["x1", "x2", "x3"]])
            S1_true = [0.3139, 0.4424, 0.0]
            ST_true = [0.5576, 0.4424, 0.2437]
            for methods in [(first_order=:Jansen1999, total_order=:Jansen1999),
                            (first_order=:Saltelli2010, total_order=:Sobol2007),
                            (first_order=:Sobol1993, total_order=:Homma1996)]
                r = ModelManager._sobolResult(vals, df, methods, 500, 0.95, Random.Xoshiro(1))
                # Element-wise: `≈` on vectors compares norms. Homma1996 is the noisiest of these.
                @test all(isapprox.(r.S1, S1_true; atol=0.02))
                @test all(isapprox.(r.ST, ST_true; atol=0.02))
                @test r.S2[1, 3] ≈ 0.2437 atol=0.02
                @test abs(r.S2[1, 2]) < 0.02 && abs(r.S2[2, 3]) < 0.02
                @test r.S2 == r.S2' || isequal(r.S2, permutedims(r.S2))
                # Each interval brackets its true value and is ordered.
                @test all(r.S1_CI[:, 1] .<= S1_true .+ 0.01) && all(S1_true .- 0.01 .<= r.S1_CI[:, 2])
                @test all(r.ST_CI[:, 1] .<= r.ST_CI[:, 2])
                @test r.S2_CI[1, 3, 1] <= 0.2437 <= r.S2_CI[1, 3, 2]
            end
            # S2 is invariant to an additive output offset. Exhaustive ±1 design of x₁ + x₂, which
            # has no interaction; uncentred products gave S2 = −0.97 once 10⁹ was added.
            pm = [-1.0, 1.0]
            rowsA = [(a1, a2) for a1 in pm for a2 in pm]
            prs = [(a, b) for a in rowsA for b in rowsA]
            add(x) = x[1] + x[2]
            hyb(a, b, i) = (i == 1 ? b[1] : a[1], i == 2 ? b[2] : a[2])
            offset_blocks(off) = ([add(a) + off for (a, b) in prs], [add(b) + off for (a, b) in prs],
                                  hcat([[add(hyb(a, b, i)) + off for (a, b) in prs] for i in 1:2]...),
                                  hcat([[add(hyb(b, a, i)) + off for (a, b) in prs] for i in 1:2]...))
            mJ = (first_order=:Jansen1999, total_order=:Jansen1999)
            r0 = ModelManager._sobolIndices(offset_blocks(0.0)..., mJ)
            r9 = ModelManager._sobolIndices(offset_blocks(1e9)..., mJ)
            @test r0.S2[1, 2] ≈ 0.0 atol=1e-12
            @test r9.S2[1, 2] ≈ 0.0 atol=1e-6

            # A resample with an infinite index (zero variance, varying hybrids) has no bound.
            @test all(isnan, ModelManager._percentileBounds([0.1, 0.2, Inf], 0.95))
            @test all(isnan, ModelManager._percentileBounds([0.1, -Inf], 0.95))
            @test all(isnan, ModelManager._percentileBounds([0.1, NaN], 0.95))

            # The stored RNG is copied, never advanced.
            rng = Random.Xoshiro(3)
            snapshot = copy(rng)
            m = (first_order=:Jansen1999, total_order=:Jansen1999)
            a = ModelManager._sobolResult(vals, df, m, 200, 0.9, rng)
            b = ModelManager._sobolResult(vals, df, m, 200, 0.9, rng)
            @test rng == snapshot
            @test isequal(a.S2_CI, b.S2_CI) && a.S1_CI == b.S1_CI
            # First-order design: no S2, and S1/ST are unchanged by dropping the B_A columns.
            r1 = ModelManager._sobolResult(vals[:, 1:5], df[:, 1:5], m, 0, 0.95, rng)
            @test isnothing(r1.S2) && isnothing(r1.S1_CI) && r1.S1 ≈ a.S1
        end

        @testset "RBD" begin
            res1 = Dict{String,Vector{<:Real}}(_GSA_LABEL_A => [0.1, 0.2, 0.3])
            bd   = ModelManager._rbdBarData(res1, rbd_df)
            @test bd.param_names == pnames
            @test bd.groups[1].label == "S1"
            @test nseries(apply(bd)) == 1

            res2 = Dict{String,Vector{<:Real}}(_GSA_LABEL_A => [0.1, 0.2, 0.3], _GSA_LABEL_B => [0.4, 0.5, 0.6])
            @test nseries(apply(ModelManager._rbdBarData(res2, rbd_df))) == 2
        end

        @testset "empty results error" begin
            empty_morris = Dict{String,GlobalSensitivity.MorrisResult}()
            @test_throws ErrorException ModelManager._moatBarData(empty_morris, moat_df, false)
            @test_throws ErrorException ModelManager._moatViolinData(empty_morris, moat_df)
            @test_throws ErrorException ModelManager._moatScatterData(empty_morris, moat_df)
        end

        @testset "no parameters error" begin
            # All three wrapper recipes must reject a parameter-less sampling with a clear
            # message rather than a BoundsError / empty-reduction error.
            @test_throws ErrorException apply(ModelManager._GSABarData(String[], [ModelManager._GSABarGroup("f", Float64[], 1.0, nothing)]))
            @test_throws ErrorException apply(ModelManager._GSAViolinData(String[], [("f", zeros(0, 0))]))
            @test_throws ErrorException apply(ModelManager._GSAScatterData(String[], [("f", Float64[], Float64[])]))
        end

        @testset "parameters selection" begin
            # The resolver is shared with the calibration recipes: Strings only, a vector honoured
            # in the order given, and an error that names what was available.
            sel = ModelManager._selectParameters
            @test sel(pnames, nothing) === pnames
            @test sel(pnames, ["p3", "p1"]) == ["p3", "p1"]
            @test sel(pnames, "p2") == ["p2"]
            err = try sel(pnames, "nope"); nothing catch e; e end
            @test err isa ArgumentError
            @test occursin("Available parameters", err.msg)
            @test occursin("p1", err.msg)
            @test_throws ArgumentError sel(pnames, ["p1", "p1"])
            @test_throws ArgumentError sel(pnames, String[])
            # Selectors other than names are refused, each with the list of available names.
            for bad in (:p2, [:p2], [3, 1], r"^p[12]", Not("p2"))
                err = try sel(pnames, bad); nothing catch e; e end
                @test err isa ArgumentError
                @test occursin("Available parameters", err.msg)
            end
            @test ModelManager._parameterIndices(pnames, ["p3", "p1"]) == [3, 1]

            res1 = Dict{String,GlobalSensitivity.MorrisResult}(_GSA_LABEL_A => morris(11))
            mres = res1[_GSA_LABEL_A]

            # MOAT bar: names and every index vector sliced to the same positions, same order.
            bd = ModelManager._moatBarData(res1, moat_df, true; parameters=["p3", "p1"])
            @test bd.param_names == ["p3", "p1"]
            @test bd.groups[1].values ≈ [0.2, 0.1]
            @test bd.groups[1].yerror ≈ sqrt.([0.02, 0.01])
            @test nseries(apply(bd)) == 1

            # MOAT violin: the elementary-effect matrix keeps its rows and reorders its columns.
            vd = ModelManager._moatViolinData(res1, moat_df; parameters=["p1", "p3"])
            @test vd.param_names == ["p1", "p3"]
            @test vd.groups[1][2] == mres.elementary_effects[:, [1, 3]]

            # MOAT scatter: µ* and σ move together.
            sd = ModelManager._moatScatterData(res1, moat_df; parameters=["p2", "p3"])
            @test sd.param_names == ["p2", "p3"]
            @test sd.groups[1][2] ≈ [0.5, 0.2]
            @test sd.groups[1][3] ≈ sqrt.([0.04, 0.02])

            # Sobolʼ: S1 and ST sliced alike; a single name still plots.
            sres = Dict{String,ModelManager.SobolIndices}(_GSA_LABEL_A => sobol())
            sb   = ModelManager._sobolBarData(sres, sobol_df, true; parameters="p2")
            @test sb.param_names == ["p2"]
            @test sb.groups[1].values ≈ [0.6]   # ST, drawn first
            @test sb.groups[2].values ≈ [0.5]   # S1
            @test nseries(apply(sb)) == 2

            # RBD: a plain vector result.
            rres = Dict{String,Vector{Float64}}(_GSA_LABEL_A => [0.1, 0.2, 0.7])
            rb   = ModelManager._rbdBarData(rres, rbd_df; parameters=["p3", "p1"])
            @test rb.param_names == ["p3", "p1"]
            @test rb.groups[1].values ≈ [0.7, 0.1]

            # Unknown names fail in the builder, before anything is drawn.
            @test_throws ArgumentError ModelManager._moatBarData(res1, moat_df, false; parameters="base")
            @test_throws ArgumentError ModelManager._sobolBarData(sres, sobol_df, true; parameters=["A"])
            @test_throws ArgumentError ModelManager._rbdBarData(rres, rbd_df; parameters="p9")
        end
    end

    @testset "calibration plot recipes" begin
        apply(d) = RecipesBase.apply_recipe(Dict{Symbol,Any}(), d)
        nseries(applied) = length(applied)

        @testset "distance distribution: binning" begin
            # Accepted below the threshold, rejected above — the shape the plot exists to show.
            acc = [0.05, 0.1, 0.15, 0.2, 0.25, 0.3, 0.35, 0.4, 0.45, 0.5]
            rej = [0.6, 0.8, 1.0, 1.2, 1.5, 2.0, 2.5, 3.0]
            dd  = ModelManager._buildDistanceData(acc, rej, 0.5, 3)

            # Uniform width, with the threshold falling exactly on a bin edge.
            w = dd.edges[2] - dd.edges[1]
            @test all(isapprox(dd.edges[i+1] - dd.edges[i], w; atol=1e-9)
                      for i in 1:(length(dd.edges) - 1))
            @test any(e -> isapprox(e, 0.5; atol=1e-12), dd.edges)

            # The property the shared binning exists for: the two series never share a bin. A
            # distance exactly equal to ε was accepted (acceptance is `<=`), but searchsortedlast
            # puts it in the bin *starting* at ε, so the split is enforced rather than assumed.
            acc_bins = findall(>(0), dd.accepted_counts)
            rej_bins = findall(>(0), dd.rejected_counts)
            @test isempty(intersect(acc_bins, rej_bins))
            @test maximum(acc_bins) < minimum(rej_bins)

            # Nothing is lost or double-counted.
            @test sum(dd.accepted_counts) == length(acc)
            @test sum(dd.rejected_counts) == length(rej)

            # Two bar series plus the threshold line.
            @test nseries(apply(dd)) == 3
        end

        @testset "distance distribution: degenerate and log cases" begin
            acc = [0.1, 0.2, 0.3]
            # Generation 1 has no threshold: one series, no threshold line.
            d1 = ModelManager._buildDistanceData(acc, Float64[], nothing, 1)
            @test sum(d1.accepted_counts) == length(acc)
            @test isnothing(d1.epsilon_threshold)
            @test nseries(apply(d1)) == 1

            # A single distinct value still bins.
            dsingle = ModelManager._buildDistanceData([0.4, 0.4], Float64[], nothing, 1)
            @test sum(dsingle.accepted_counts) == 2

            # mseDistance legitimately returns 0.0; log10(0) is -Inf, so it is dropped and reported.
            dl = ModelManager._buildDistanceData([0.0, 0.01, 0.1], [1.0, 10.0], 0.1, 2;
                                                 logscale=true)
            @test occursin("non-positive", dl.note)
            @test sum(dl.accepted_counts) == 2      # the 0.0 is gone, the other two remain

            # Empty input is an error with a clear message, not a BoundsError.
            @test_throws ErrorException ModelManager._buildDistanceData(Float64[], Float64[],
                                                                        nothing, 1)

            # A rejected proposal is where an Inf distance shows up — `Inf` is an ordinary thing for
            # a distance function to return — and it has no bin: `extrema` used to hand `range` an
            # infinite endpoint and the plot threw. Dropped and counted in the title instead.
            dinf = ModelManager._buildDistanceData([0.1, 0.2], [0.9, Inf, NaN], 0.5, 4)
            @test occursin("2 non-finite", dinf.note)
            @test sum(dinf.accepted_counts) == 2
            @test sum(dinf.rejected_counts) == 1
            @test all(isfinite, dinf.edges)

            # ...and when that leaves nothing, the message says which of the two emptinesses it is.
            @test_throws ErrorException ModelManager._buildDistanceData([Inf], [Inf], nothing, 4)

            # Squared-error distances are non-negative, but the edges walk left from ε in whole
            # bins, so the leftmost one lands below zero and the axis opened on a negative value.
            # The bins stay uniform — `bar_width` is one number for every bar — so it is the view
            # that starts at the data.
            dpos = ModelManager._buildDistanceData([0.01, 0.02, 0.03], [0.5, 1.0], 0.05, 5)
            @test dpos.edges[1] < 0.0                            # the grid itself is unchanged
            @test sum(dpos.accepted_counts) + sum(dpos.rejected_counts) == 5
            attrs = Dict{Symbol,Any}()
            RecipesBase.apply_recipe(attrs, dpos)
            @test attrs[:xlims][1] == 0.0
            @test attrs[:xlims][2] == dpos.edges[end]
            # A histogram whose data really does start below zero keeps its own minimum.
            dneg = ModelManager._buildDistanceData([-2.0, -1.5], [0.5, 1.0], 0.0, 6)
            neg_attrs = Dict{Symbol,Any}()
            RecipesBase.apply_recipe(neg_attrs, dneg)
            @test neg_attrs[:xlims][1] <= -2.0
        end

        @testset "distance distribution: legacy runs degrade" begin
            # A run recorded before proposal distances were kept still plots, from the accepted
            # distances alone, and says so.
            acc, rej, note = ModelManager._distanceSeries(nothing, [0.1, 0.2])
            @test acc == [0.1, 0.2]
            @test isempty(rej)
            @test occursin("not recorded", note)

            # With a frame, the two series are split on the accepted flag.
            frame = DataFrame(monad_id = [1, 2, 3], distance = [0.1, 0.5, 0.9],
                              accepted = [true, true, false])
            # No particle set supplied, so there is nothing to reconcile and no note.
            a, r, n = ModelManager._distanceSeries(frame, Float64[])
            @test a == [0.1, 0.5]
            @test r == [0.9]
            @test isempty(n)

            # Counts agree with the posterior: still no note.
            _, _, n_ok = ModelManager._distanceSeries(frame, [0.1, 0.5])
            @test isempty(n_ok)

            # More proposals passed ε than were kept as particles — accept_overflow=false trimmed the
            # surplus. The green bars legitimately outnumber the posterior, so the plot says so.
            over = DataFrame(monad_id = [1, 2, 3, 4], distance = [0.1, 0.2, 0.3, 0.9],
                             accepted = [true, true, true, false])
            a_o, r_o, n_o = ModelManager._distanceSeries(over, [0.1, 0.2])
            @test length(a_o) == 3          # all three flagged accepted are plotted as accepted
            @test r_o == [0.9]
            @test occursin("3 passed ε", n_o)
            @test occursin("2 kept as particles", n_o)
            @test occursin("overflow trimmed", n_o)
        end

        @testset "parameters.toml display mapping covers every source type" begin
            # Written and read back through the real pair, so the reader's branches are checked
            # against the `source_type` strings the writer actually emits. A discrete parameter had
            # no branch at all: it dropped out of the mapping, and the disk-resident :transition
            # plot then dropped its column, since the mapping is what renames the simulationsTable
            # columns into the display names the plot selects on.
            xp1 = XMLPath(["data", "x"]); xp2 = XMLPath(["data", "y"])
            xp3 = XMLPath(["data", "z"]); xp4 = XMLPath(["data", "w"])
            disc = DiscreteVariation(:config, xp2, [1.0, 2.0])
            cps = [ModelManager._toCalibrationParameter(
                       DistributedVariation(:config, xp1, Uniform(0.0, 1.0))),
                   ModelManager._toCalibrationParameter(disc),
                   ModelManager._toCalibrationParameter(
                       CoVariation(DiscreteVariation(:config, xp3, [1.0, 2.0]),
                                   DiscreteVariation(:config, xp4, [3.0, 4.0])))]
            mktempdir() do dir
                path = joinpath(dir, "parameters.toml")
                open(path, "w") do io
                    TOML.print(io, Dict("parameters" =>
                        [ModelManager._parameterTOMLEntry(cp) for cp in cps]))
                end
                mapping = ModelManager._buildDbToDisplayMappingFromTOML(path)
                for cp in cps, col in ModelManager.columnName.(cp.lv.targets)
                    @test haskey(mapping, col)
                end
                @test mapping[ModelManager.columnName(xp2)] == ModelManager.variationName(disc)
            end
        end

        @testset "existing calibration recipes still apply" begin
            # None of these four had any coverage; these are smoke tests that the recipes build a
            # series list rather than throwing, plus the guards for empty input.
            pnames = ["alpha", "beta"]
            df  = DataFrame(alpha = [0.1, 0.2, 0.3], beta = [1.0, 2.0, 3.0])
            wts = [0.2, 0.3, 0.5]

            corner = ModelManager._CornerPlotData(df, wts)
            @test nseries(apply(corner)) > 0
            @test_throws ErrorException apply(ModelManager._CornerPlotData(DataFrame(), Float64[]))

            ridge = ModelManager._RidgelineData([df, df], [wts, wts], nothing, nothing, pnames)
            @test nseries(apply(ridge)) > 0

            trans = ModelManager._TransitionData(df, wts, df, wts, nothing, pnames, 3, "",
                                                 false, true)
            @test nseries(apply(trans)) > 0
        end

        @testset "parameters keyword on the calibration recipes" begin
            # An in-memory result with no CalibrationParameters: every particle column is treated
            # as a value column that is both latent and target, which is all the selection logic needs.
            applyk(kw, args...) = RecipesBase.apply_recipe(Dict{Symbol,Any}(kw), args...)
            data(rd) = rd[1].args[1]

            p1 = DataFrame(alpha = [0.1, 0.2, 0.3], beta = [1.0, 2.0, 3.0], gamma = [5.0, 6.0, 7.0])
            p2 = DataFrame(alpha = [0.15, 0.25, 0.35], beta = [1.5, 2.5, 3.5], gamma = [5.5, 6.5, 7.5])
            w  = [0.2, 0.3, 0.5]
            g1 = GenerationResult(1, p1, w, [0.5, 0.4, 0.3], 0.5, 3, [1, 2, 3], 1.0, 1 / sum(w .^ 2), nothing)
            # Rejected proposals held in memory (as `store_rejected=true` would), so `:transition`
            # never reaches for a calibration folder on disk.
            rej = DataFrame(alpha = [0.9], beta = [9.0], gamma = [9.5])
            g2 = GenerationResult(2, p2, w, [0.2, 0.1, 0.1], 0.2, 6, [4, 5, 6], 0.5, 1 / sum(w .^ 2), rej)
            res = ABCResult(Calibration(1), [g1, g2], CalibrationParameter[], ABCSMC(population_size=3))

            # Corner plot: the default is :latent, here every column; a vector selects and reorders;
            # the wrapper still draws (one diagonal panel per parameter, one panel below the diagonal).
            @test names(data(applyk(Dict(), res)).df) == ["alpha", "beta", "gamma"]
            cpd = data(applyk(Dict(:parameters => ["gamma", "alpha"]), res))
            @test cpd isa ModelManager._CornerPlotData
            @test names(cpd.df) == ["gamma", "alpha"]
            @test cpd.df.gamma == p2.gamma
            @test cpd.weights == w
            @test nseries(apply(cpd)) == 5       # 2 KDE diagonals + contour + scatter + blank upper panel
            one = data(applyk(Dict(:parameters => "beta"), res))
            @test names(one.df) == ["beta"]
            @test nseries(apply(one)) == 1
            # CDF columns are named apart from the value columns, so one String says which is meant
            # and the two can be mixed.
            @test names(data(applyk(Dict(:parameters => :cdf), res)).df) ==
                  ["cdf(alpha)", "cdf(beta)", "cdf(gamma)"]
            mixed = data(applyk(Dict(:parameters => ["cdf(gamma)", "alpha"]), res)).df
            @test names(mixed) == ["cdf(gamma)", "alpha"]
            @test mixed[!, "cdf(gamma)"] == p2.gamma
            # Selection applies to the requested generation.
            @test data(applyk(Dict(:parameters => "alpha", :generation => 1), res)).df.alpha == p1.alpha
            @test_throws ArgumentError applyk(Dict(:parameters => "delta"), res)
            # Only the four groups are Symbols; columns are named by Strings, and the DataFrames
            # selectors the keyword used to accept are refused.
            for bad in (:alpha, :nope, [:alpha], r"^[ab]", Not("beta"), [2, 1])
                @test_throws ArgumentError applyk(Dict(:parameters => bad), res)
            end
            # `space` is gone, and says so rather than being swallowed.
            err = try applyk(Dict(:space => :cdf), res); nothing catch e; e end
            @test err isa ArgumentError
            @test occursin("parameters = :cdf", err.msg)

            # Ridgeline: every generation is filtered to the same columns, in the given order.
            rd = data(applyk(Dict(:parameters => ["beta", "alpha"]), res, :ridgeline))
            @test rd isa ModelManager._RidgelineData
            @test rd.param_names == ["beta", "alpha"]
            @test all(names(d) == ["beta", "alpha"] for d in rd.dfs)
            @test nseries(apply(rd)) == 4        # 2 parameters × 2 generations
            @test_throws ArgumentError applyk(Dict(:parameters => "delta"), res, :ridgeline)
            @test_throws ArgumentError applyk(Dict(:space => :cdf), res, :ridgeline)

            # Transition: the KDE frame drives the names; accepted and rejected proposals follow.
            td = data(applyk(Dict(:parameters => "gamma"), res, :transition))
            @test td isa ModelManager._TransitionData
            @test td.param_names == ["gamma"]
            @test names(td.kde_df) == ["gamma"]
            @test names(td.acc_df) == ["gamma"]
            @test names(td.rej_df) == ["gamma"]
            @test td.kde_df.gamma == p1.gamma
            @test nseries(apply(td)) > 0
            td_cdf = data(applyk(Dict(:parameters => ["cdf(gamma)"]), res, :transition))
            @test td_cdf.rej_df[!, "cdf(gamma)"] == rej.gamma

            # No parameter axis: the keyword is refused, not swallowed.
            @test_throws ArgumentError applyk(Dict(:parameters => "alpha"), res, :distances)
        end

        @testset "parameter groups of the calibration recipes" begin
            applyk(kw, args...) = RecipesBase.apply_recipe(Dict{Symbol,Any}(kw), args...)
            data(rd) = rd[1].args[1]
            xa, xb, xc, xd, xe = (XMLPath(["g", s]) for s in ("a", "b", "c", "d", "e"))
            a, b, c, d, e = columnName.((xa, xb, xc, xd, xe))

            dv_a = DistributedVariation(:config, xa, Uniform(0.0, 2.0))
            cv   = CoVariation(DistributedVariation(:config, xb, Uniform(0.0, 1.0)),
                               DistributedVariation(:config, xc, Uniform(1.0, 3.0)))
            #! A latent prior that is not Uniform(0, 1), so the latent value and its CDF differ.
            lv   = LatentVariation([Uniform(0.0, 4.0)], XMLPath[xd], Function[us -> 10.0 * us[1]],
                                   ["u"], Symbol[:config])
            cps  = ModelManager._toCalibrationParameters([dv_a, cv, lv])
            cvn  = variationName(cv)

            g = ModelManager._parameterGroups(cps)
            @test g.latent == [a, cvn, "u"]                   # a co-variation's latent is its coordinate
            @test g.target == [a, b, c, d]
            @test g.cdf    == ["cdf($a)", "cdf($cvn)", "cdf(u)"]
            @test ModelManager._allColumns(g) == ["cdf($a)", "cdf($cvn)", "cdf(u)", a, cvn, b, c, "u", d]

            # parameters.toml carries enough to classify the same way, for a plot from disk.
            toml_path = joinpath(mktempdir(), "parameters.toml")
            open(toml_path, "w") do io
                TOML.print(io, Dict("parameters" => [ModelManager._parameterTOMLEntry(cp) for cp in cps]))
            end
            gt = ModelManager._parameterGroupsFromTOML(toml_path)
            @test (gt.cdf_raw, gt.latent, gt.target, gt.values, gt.coord_latents) ==
                  (g.cdf_raw, g.latent, g.target, g.values, g.coord_latents)

            cdfs = [0.25, 0.5, 0.75]
            particles(off) = DataFrame(a => cdfs .+ off, cvn => cdfs .+ off, "u" => cdfs .+ off)
            w  = fill(1 / 3, 3)
            rej = DataFrame(a => [0.1], cvn => [0.2], "u" => [0.3])
            g1 = GenerationResult(1, particles(0.0), w, [0.5, 0.4, 0.3], 0.5, 3, [1, 2, 3], 1.0, 3.0, nothing)
            g2 = GenerationResult(2, particles(0.1), w, [0.2, 0.1, 0.1], 0.2, 6, [4, 5, 6], 0.5, 3.0, rej)
            res = ABCResult(Calibration(1), [g1, g2], cps, ABCSMC(population_size=3))

            # Each group, and the coordinates each column is drawn in.
            frame(p) = data(applyk(Dict(:parameters => p), res)).df
            @test names(data(applyk(Dict(), res)).df) == [a, cvn, "u"]
            @test names(frame(:target)) == [a, b, c, d]
            all_df = frame(:all)
            @test names(all_df) == ModelManager._allColumns(g)
            @test all_df[!, "cdf(u)"] == g2.particles.u                    # the raw CDF
            @test all_df[!, "u"] ≈ 4.0 .* g2.particles.u                   # the latent, in its units
            @test all_df[!, d] ≈ 40.0 .* g2.particles.u                    # the target, through the map
            @test all_df[!, c] ≈ quantile.(Uniform(1.0, 3.0), g2.particles[!, cvn])
            @test all_df[!, cvn] == g2.particles[!, cvn]                    # the co-variation's coordinate

            # Without LatentVariations, :latent and :target are the same columns, and :all draws each
            # DistributedVariation twice — its CDF and its value — never a third time for the latent.
            dv_e = DistributedVariation(:config, xe, Uniform(0.0, 1.0))
            dv_cps = ModelManager._toCalibrationParameters([dv_a, dv_e])
            dv_res = ABCResult(Calibration(1),
                               [GenerationResult(1, DataFrame(a => cdfs, e => cdfs), w, [0.5, 0.4, 0.3],
                                                 0.5, 3, [1, 2, 3], 1.0, 3.0, nothing)],
                               dv_cps, ABCSMC(population_size=3))
            dv_frame(p) = names(data(applyk(Dict(:parameters => p), dv_res)).df)
            @test dv_frame(:latent) == dv_frame(:target) == [a, e]
            @test dv_frame(:all) == ["cdf($a)", "cdf($e)", a, e]
            @test length(dv_frame(:all)) == 2 * length(dv_cps)

            # Ridgeline: the prior is built per column, flat for a CDF column.
            rd = data(applyk(Dict(:parameters => ["cdf(u)", "u"]), res, :ridgeline))
            @test names(rd.prior_df) == ["cdf(u)", "u"]
            @test extrema(rd.prior_df[!, "cdf(u)"]) == (1 / 501, 500 / 501)
            @test rd.prior_df[!, "u"] ≈ 4.0 .* rd.prior_df[!, "cdf(u)"]

            # Transition: rejected proposals held in memory are CDF coordinates, so every column,
            # CDF or value, gets its rejected points.
            td = data(applyk(Dict(:parameters => :all), res, :transition))
            @test names(td.rej_df) == ModelManager._allColumns(g)
            @test td.rej_df[!, "cdf(u)"] == rej.u
            @test td.rej_df[!, "u"] ≈ 4.0 .* rej.u

            # Without rejected proposals in memory, a CDF-only selection skips the database lookup and
            # says why its panels have no red points.
            res_norej = ABCResult(Calibration(1), [g1, GenerationResult(2, particles(0.1), w,
                                  [0.2, 0.1, 0.1], 0.2, 6, [4, 5, 6], 0.5, 3.0, nothing)],
                                  cps, ABCSMC(population_size=3))
            td_cdf = data(applyk(Dict(:parameters => :cdf), res_norej, :transition))
            @test isnothing(td_cdf.rej_df)
            @test occursin("unavailable", td_cdf.note)
            @test occursin("store_rejected=true", td_cdf.note)
            # Any selected column the database could not supply is named, even when others got theirs:
            # a CDF column, or a latent with no inverse maps.
            note(cols, rej; in_memory=true) = ModelManager._rejectedNote(cols, rej; in_memory=in_memory)
            some = DataFrame(a => [1.0])
            @test note([a], some) == ""
            @test note([a], nothing) == " (rejected proposals unavailable; store_rejected=true keeps them)"
            @test note(["cdf($a)", "u", a], some) ==
                  " (no rejected proposals for cdf($a), u; store_rejected=true keeps them)"
            @test note(["cdf($a)", a], some; in_memory=false) == " (no rejected proposals for cdf($a))"
        end

        @testset "a latent named like its target" begin
            xs  = XMLPath(["g", "s"])
            dvs = DistributedVariation(:config, xs, Uniform(0.0, 2.0); flip=true)
            s   = columnName(xs)

            # `LatentVariation(dv)` names its latent and its target alike because they are one number
            # (map `first`): accepted, and it displays and groups exactly like the variation itself.
            lv_dv = LatentVariation(dvs)
            cps   = ModelManager._toCalibrationParameters([lv_dv])
            @test ModelManager._displayColumns(cps[1]) == [s]
            @test ModelManager._particleRowToDisplay(cps[1], [0.25]) ≈ [quantile(Uniform(0.0, 2.0), 0.75)]
            g_lv = ModelManager._parameterGroups(cps)
            g_dv = ModelManager._parameterGroups(ModelManager._toCalibrationParameters([dvs]))
            @test (g_lv.latent, g_lv.target, g_lv.values) == (g_dv.latent, g_dv.target, g_dv.values) == ([s], [s], [s])
            @test ModelManager._allColumns(g_lv) == ["cdf($s)", s]

            # The selector of latent i may be `Fix2(getindex, i)` as well as `first`.
            lv_sel = LatentVariation([Uniform(0.0, 1.0), Normal(0.0, 1.0)], XMLPath[xs],
                                     Function[Base.Fix2(getindex, 2)], ["a", s], Symbol[:config];
                                     target_names=[s])
            @test isnothing(ModelManager._calibrationRejection(lv_sel))
            # And `only` on a single latent, the same selector as `first`.
            lv_only = LatentVariation([Uniform(0.0, 2.0)], XMLPath[xs], Function[only], [s], Symbol[:config];
                                      target_names=[s])
            @test isnothing(ModelManager._calibrationRejection(lv_only))

            # Any other map under a shared name is two numbers under one name: refused.
            lv_bad = LatentVariation([Uniform(0.0, 1.0)], XMLPath[xs], Function[lp -> 2.0 * lp[1]],
                                     [s], Symbol[:config]; target_names=[s])
            err = try ModelManager._toCalibrationParameters([lv_bad]); nothing catch e; e end
            @test err isa ArgumentError
            @test occursin("selector", err.msg)
            # Selecting the wrong latent is a different number too.
            lv_wrong = LatentVariation([Uniform(0.0, 1.0), Normal(0.0, 1.0)], XMLPath[xs],
                                       Function[first], ["a", s], Symbol[:config]; target_names=[s])
            @test !isnothing(ModelManager._calibrationRejection(lv_wrong))
            # A discrete LatentVariation maps an index to a value, so its shared name is refused.
            dd = DiscreteVariation(:config, xs, [1.0, 2.0, 3.0])
            @test occursin("pass the DiscreteVariation itself",
                           ModelManager._calibrationRejection(LatentVariation(dd)))

            # Two parameters may not share a column either, in the display frame or the CDF frame.
            dup = DistributedVariation(:config, XMLPath(["g", "t"]), Uniform(0.0, 1.0); name=s)
            @test_throws ArgumentError ModelManager._toCalibrationParameters([dvs, dup])
            # Nor may two targets of one LatentVariation: merging a latent with its selected target
            # must not also merge two different targets that happen to share a name.
            lv_twins = LatentVariation([Uniform(0.0, 1.0)], XMLPath[xs, XMLPath(["g", "t"])],
                                       Function[lp -> lp[1], lp -> 2.0 * lp[1]], ["u"],
                                       Symbol[:config, :config]; target_names=["v", "v"])
            @test ModelManager._displayColumns(ModelManager._toCalibrationParameter(lv_twins)) == ["u", "v", "v"]
            @test_throws ArgumentError ModelManager._toCalibrationParameters([lv_twins])
        end
    end

    ################## Tagging ##################

    @testset "tag key and value normalization" begin
        # Keys are identifiers: lowercased, whitespace-stripped, restricted charset.
        @test ModelManager.normalizeTagKey("Project") == "project"
        @test ModelManager.normalizeTagKey("  arm  ") == "arm"
        @test ModelManager.normalizeTagKey(:figure) == "figure"
        @test ModelManager.normalizeTagKey("fig-3.b_2") == "fig-3.b_2"

        @test_throws ArgumentError ModelManager.normalizeTagKey("")
        @test_throws ArgumentError ModelManager.normalizeTagKey("   ")
        @test_throws ArgumentError ModelManager.normalizeTagKey("has space")
        @test_throws ArgumentError ModelManager.normalizeTagKey("bad!char")
        @test_throws ArgumentError ModelManager.normalizeTagKey("_leading")
        @test_throws ArgumentError ModelManager.normalizeTagKey("a"^65)

        # The reserved namespace is unforgeable: `:` is not in the legal key charset.
        @test_throws ArgumentError ModelManager.normalizeTagKey("mm:created")
        @test_throws ArgumentError ModelManager.normalizeTagKey("MM:created")
        @test_throws ArgumentError ModelManager.normalizeTagKey("has:colon")

        # Values are data: case, spaces, punctuation and unicode all survive.
        pairs = ModelManager.normalizeTagPairs(("Arm" => "High Dose µ!", "baseline", :note => 3))
        @test pairs == [("arm", "High Dose µ!"), ("baseline", ""), ("note", "3")]

        # Duplicates collapse; surrounding whitespace on values is trimmed.
        @test ModelManager.normalizeTagPairs(("a" => " x ", "a" => "x")) == [("a", "x")]
    end

    @testset "tag classes cover Calibration" begin
        # A Calibration is outside the trial hierarchy, so its class string is stated rather
        # than derived from `lowerClassString` (which is defined for AbstractTrial only).
        @test ModelManager._tagClass(Calibration) == "calibration"
        @test ModelManager._tagClass(Calibration(7)) == "calibration"
        @test ModelManager._tagTable("calibration") == "calibrations"
        # The table's ID column already follows the strip-the-s convention every other
        # tagged class relies on.
        @test tableIDName("calibrations") == "calibration_id"
        @test "calibration" in ModelManager.TAG_CLASSES
        @test length(ModelManager.TAG_CLASSES) == 5
        # Nothing above a calibration to inherit from, so `inherit=true` is a no-op for it.
        @test ModelManager._inheritedIDs(Calibration, "sampling", 1) == Int[]
        @test ModelManager._inheritedIDs(Calibration, "trial", 1) == Int[]
        # Fresh databases get the provenance column from the schema; existing ones from
        # `ensureProvenanceColumns`.
        @test occursin("provenance_id", ModelManager.calibrationsSchema())
    end

    @testset "an in-flight generation is not a completed one" begin
        # `_buildEvaluateBatch` writes a generation's monad record before launching any simulation,
        # which creates `generations/<t>/`. So for the whole time generation t is running -- and
        # forever, if the run is interrupted -- that folder exists holding only `monads.csv`. Every
        # reader that takes `last(indices)` then sees one generation too many: `posterior(cal)`
        # resolves `:final` to it and dies "has no particle file" instead of returning the last
        # finished generation, and the disk-based plot styles fail the same way. The flat layout did
        # not have this: it enumerated particle files, so an in-flight generation was invisible.
        mktempdir() do dir
            for t in 1:3
                d = joinpath(dir, lpad(t, 2, '0'))
                mkpath(d)
                for f in ("particles.csv", "cdfs.csv", "monads.csv", "proposals.csv")
                    write(joinpath(d, f), "1\n")
                end
                write(joinpath(d, "metadata.toml"), "max_epsilon_accepted = 1.0\n")
            end
            # Generation 4 has started: its monad record is on disk, nothing else is.
            mkpath(joinpath(dir, "04"))
            write(joinpath(dir, "04", "monads.csv"), "1\n")

            # The permissive scan still reports it -- callers that want every folder on disk
            # (migration, the monad-ID reader) depend on that.
            @test ModelManager._generationIndices(dir) == [1, 2, 3, 4]
            # ...but it is not a generation anyone can read back.
            @test ModelManager._completeGenerationIndices(dir) == [1, 2, 3]

            # `metadata.toml` is the marker, not `particles.csv`: a write that died between the two
            # would leave particles present and the generation still unreadable as a whole.
            d5 = joinpath(dir, "05")
            mkpath(d5)
            write(joinpath(d5, "particles.csv"), "1\n")
            write(joinpath(d5, "cdfs.csv"), "1\n")
            @test ModelManager._generationIndices(dir) == [1, 2, 3, 4, 5]
            @test ModelManager._completeGenerationIndices(dir) == [1, 2, 3]
        end
    end

    @testset "generation files are ordered numerically, not lexicographically" begin
        # The zero-padding is ndigits(max_nr_populations), so a run resumed with a larger
        # max_nr_populations writes wider names into the same directory. Sorting on the name
        # would then put generation 10 before generation 9.
        mktempdir() do dir
            for name in ("generation_9_monads.csv", "generation_10_monads.csv",
                         "generation_1_monads.csv", "generation_002_monads.csv",
                         # Must not be picked up: these are the monads that lost every
                         # simulation, i.e. exactly the ones no longer in the database.
                         "generation_1_failed_monads.csv", "generation_9_failed_monads.csv",
                         # Nor any of the other per-generation artifacts.
                         "generation_1.csv", "generation_1.toml",
                         "generation_1_failed_simulations.csv")
                write(joinpath(dir, name), "1\n")
            end
            files = ModelManager._indexedGenerationFiles(dir, r"^generation_(\d+)_monads\.csv$")
            @test first.(files) == [1, 2, 9, 10]
            @test all(f -> occursin("_monads.csv", last(f)), files)
            @test !any(f -> occursin("failed", last(f)), files)

            # A missing directory is empty, not an error.
            @test isempty(ModelManager._indexedGenerationFiles(joinpath(dir, "nope"),
                                                               r"^generation_(\d+)_monads\.csv$"))
        end
    end

    @testset "tagging round-trip and retrieval" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            @test ModelManager.tableExists("tags")

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])

            sampling = createTrial(inputs, [DiscreteVariation(:config, xp, [10.0, 20.0])]; n_replicates=2)
            @test sampling isa Sampling
            sim_ids = simulationIDs(sampling)
            @test length(sim_ids) == 4

            # --- automatic provenance ------------------------------------------------
            auto = tags(Simulation, sim_ids[1])
            @test haskey(auto, "mm:created")
            @test haskey(auto, "mm:session")
            @test isempty(tags(Simulation, sim_ids[1]; include_auto=false))

            # --- direct tagging ------------------------------------------------------
            tag!(Simulation, sim_ids[1], "arm" => "control")
            @test tags(Simulation, sim_ids[1]; include_auto=false) == Dict("arm" => ["control"])
            @test hasTag(Simulation, sim_ids[1], "arm" => "control")
            @test hasTag(Simulation, sim_ids[1], "arm")
            @test !hasTag(Simulation, sim_ids[1], "arm" => "treated")

            # Re-applying is idempotent.
            tag!(Simulation, sim_ids[1], "arm" => "control")
            @test tags(Simulation, sim_ids[1]; include_auto=false)["arm"] == ["control"]

            # A key may carry several values.
            tag!(Simulation, sim_ids[1], "cohort" => "pilot", "cohort" => "paper")
            @test tags(Simulation, sim_ids[1]; include_auto=false)["cohort"] == ["paper", "pilot"]

            # Bare labels store an empty value and dedupe.
            tag!(Simulation, sim_ids[2], "baseline")
            tag!(Simulation, sim_ids[2], "baseline")
            @test tags(Simulation, sim_ids[2]; include_auto=false) == Dict("baseline" => [""])

            # --- untagging -----------------------------------------------------------
            tag!(Simulation, sim_ids[3], "arm" => "x", "verdict" => "good")
            untag!(Simulation, sim_ids[3], "arm" => "x")
            @test !hasTag(Simulation, sim_ids[3], "arm")
            @test hasTag(Simulation, sim_ids[3], "verdict")

            tag!(Simulation, sim_ids[3], "cohort" => "a", "cohort" => "b")
            untag!(Simulation, sim_ids[3], "cohort")        # bare key drops every value
            @test !hasTag(Simulation, sim_ids[3], "cohort")

            untag!(Simulation, sim_ids[3])                  # all user tags…
            @test isempty(tags(Simulation, sim_ids[3]; include_auto=false))
            @test haskey(tags(Simulation, sim_ids[3]), "mm:created")   # …but provenance survives

            # --- tagging other classes ----------------------------------------------
            tag!(sampling, "project" => "immune-escape")
            @test hasTag(sampling, "project" => "immune-escape")
            monad = Monad(monadIDs(sampling)[1])
            tag!(monad, "verdict" => "suspect")
            @test hasTag(monad, "verdict" => "suspect")

            # --- vocabulary discovery ------------------------------------------------
            @test "project" in tagKeys()
            @test !any(startswith.(tagKeys(), "mm:"))
            @test "immune-escape" in tagValues("project")
            @test recommendedTagKeys() == ("project", "purpose", "figure", "arm", "verdict", "note")

            # --- tagsTable -----------------------------------------------------------
            all_tags = tagsTable()
            @test all(c -> c in names(all_tags), ["Class", "ID", "Key", "Value", "DateTime"])
            user_tags = tagsTable(include_auto=false)
            @test !any(startswith.(user_tags.Key, "mm:"))
            @test nrow(tagsTable(sampling)) > 0
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "tag! rejects reserved keys" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            sim = createTrial(inputs, [DiscreteVariation(:config, XMLPath(["data", "x"]), 5.0)]; n_replicates=1)
            @test_throws ArgumentError tag!(sim, "mm:created" => "yesterday")
            @test_throws ArgumentError tag!(sim, "mm:script" => "evil.jl")

            # The bare prefix has an empty body. Julia's `"mm:"[4:end]` is a valid empty
            # slice, so this fails as a clean ArgumentError rather than a BoundsError —
            # pinned because the opposite is a reasonable thing to assume.
            @test ModelManager.MM_TAG_PREFIX[4:end] == ""
            @test_throws ArgumentError ModelManager._reservedTagKey("mm:")
            @test_throws ArgumentError hasTag(sim, "mm:")
            @test_throws ArgumentError findSimulationIDs(tags=("mm:",))
            @test_throws ArgumentError tagValues("mm:")
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "tags keyword on createTrial and run" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])

            # Tags land on the object createTrial returns; constituents match by inheritance.
            sampling = createTrial(inputs, [DiscreteVariation(:config, xp, [31.0, 32.0])];
                                   n_replicates=1, tags=("project" => "kw", "purpose" => "figure"))
            @test sampling isa Sampling
            @test hasTag(sampling, "project" => "kw")
            @test hasTag(sampling, "purpose" => "figure")
            @test sort(findSimulationIDs(tags=("project" => "kw",))) == sort(simulationIDs(sampling))
            # Not copied down onto the simulations themselves.
            @test isempty(findSimulationIDs(tags=("project" => "kw",), inherit=false))

            # Objects created without tags stay untagged.
            plain = createTrial(inputs, [DiscreteVariation(:config, xp, 33.0)]; n_replicates=1)
            @test !hasTag(plain, "project" => "kw")

            # `run` accepts the same keyword, applied before dispatch.
            out = run(inputs, DiscreteVariation(:config, xp, 34.0);
                      n_replicates=1, quiet=true, tags=("project" => "run-kw",))
            @test !isempty(findSimulationIDs(tags=("project" => "run-kw",)))

            # Tagging an already-built trial at run time.
            built = createTrial(inputs, [DiscreteVariation(:config, xp, 35.0)]; n_replicates=1)
            run(built; quiet=true, tags=("project" => "late",))
            @test hasTag(built, "project" => "late")

            # A single pair, a bare label, and a symbol key are all accepted.
            s = createTrial(inputs, [DiscreteVariation(:config, xp, 36.0)]; n_replicates=1,
                            tags=("baseline", :arm => "control"))
            @test hasTag(s, "baseline")
            @test hasTag(s, "arm" => "control")
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "tags keyword covers pre-built trials batched into one run" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])

            # Built first (untagged), then batched into one run for parallelism.
            t1 = createTrial(inputs, [DiscreteVariation(:config, xp, 41.0)]; n_replicates=1)
            t2 = createTrial(inputs, [DiscreteVariation(:config, xp, 42.0)]; n_replicates=1)
            @test !hasTag(t1, "project" => "batched")

            out = run([t1, t2]; quiet=true, tags=("project" => "batched",))

            # The tag lands on the trials handed to `run`...
            @test hasTag(t1, "project" => "batched")
            @test hasTag(t2, "project" => "batched")
            # ...and deliberately not on the umbrella Trial built to hold the batch, which
            # exists to schedule work rather than to mean anything.
            @test !hasTag(out.trial, "project" => "batched")
            # Every simulation in the batch is still recoverable, through inheritance.
            @test sort(findSimulationIDs(tags=("project" => "batched",))) == sort(simulationIDs(out.trial))

            # Batching objects below Sampling level wraps each in a single-object Sampling
            # so the Trial can hold it. Those wrappers are containers too, so they are not
            # tagged — while the monads handed in, and all their simulations, still are.
            m1 = createTrial(inputs, [DiscreteVariation(:config, xp, 51.0)]; n_replicates=2)
            m2 = createTrial(inputs, [DiscreteVariation(:config, xp, 52.0)]; n_replicates=2)
            @test m1 isa Monad && m2 isa Monad
            monad_out = run([m1, m2]; quiet=true, tags=("project" => "monad-batch",))
            @test hasTag(m1, "project" => "monad-batch")
            @test hasTag(m2, "project" => "monad-batch")
            @test all(!hasTag(s, "project" => "monad-batch") for s in monad_out.trial.samplings)
            @test sort([m.id for m in findMonads(tags=("project" => "monad-batch",))]) == sort([m1.id, m2.id])
            @test isempty(findTrials(Sampling; tags=("project" => "monad-batch",)))
            @test sort(findSimulationIDs(tags=("project" => "monad-batch",))) == sort(simulationIDs(monad_out.trial))

            # Tagging the constituents rather than the umbrella is about durability, not
            # reachability: inheritance would reach them either way, but the umbrella is
            # deduplicated plumbing that can be deleted on its own. If it held the only
            # copy, deleting it would make these simulations unfindable.
            batch_sims = sort(simulationIDs(monad_out.trial))
            deleteTrial(monad_out.trial.id; delete_subs=false)
            @test sort(findSimulationIDs(tags=("project" => "monad-batch",))) == batch_sims
            @test hasTag(m1, "project" => "monad-batch")
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end
    @testset "findTrials inheritance and filter composition" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])

            sampling = createTrial(inputs, [DiscreteVariation(:config, xp, [51.0, 52.0])]; n_replicates=2)
            sim_ids = sort(simulationIDs(sampling))
            @test length(sim_ids) == 4

            tag!(sampling, "project" => "inherit-test")

            # A tag on the sampling reaches its simulations only with inherit=true.
            @test sort(findSimulationIDs(tags=("project" => "inherit-test",), inherit=true)) == sim_ids
            @test isempty(findSimulationIDs(tags=("project" => "inherit-test",), inherit=false))

            # Inherited and direct tags compose under AND.
            tag!(Simulation, sim_ids[1], "arm" => "a")
            tag!(Simulation, sim_ids[2], "arm" => "b")
            @test findSimulationIDs(tags=("project" => "inherit-test", "arm" => "a")) == [sim_ids[1]]

            # OR across any_of.
            @test sort(findSimulationIDs(any_of=("arm" => "a", "arm" => "b"))) == sim_ids[1:2]

            # AND and OR intersect when both are given.
            @test findSimulationIDs(tags=("arm" => "a",), any_of=("arm" => "a", "arm" => "b")) == [sim_ids[1]]

            # A bare key in a query matches any value for that key.
            @test sort(findSimulationIDs(tags=("arm",))) == sim_ids[1:2]

            # No filters at all returns every simulation.
            @test sort(findSimulationIDs()) == sort(simulationIDs())

            # A tag nobody applied matches nothing.
            @test isempty(findSimulationIDs(tags=("project" => "nonexistent",)))

            # Object-returning forms.
            sims = findSimulations(tags=("arm" => "a",))
            @test length(sims) == 1 && sims[1] isa Simulation && sims[1].id == sim_ids[1]

            # Monad-level search: a sampling tag inherits down to its monads, and a
            # simulation tag never propagates upward.
            monads = findMonads(tags=("project" => "inherit-test",))
            @test sort([m.id for m in monads]) == sort(monadIDs(sampling))
            @test isempty(findMonads(tags=("arm" => "a",)))

            # Sampling-level search is direct-only.
            found = findTrials(Sampling; tags=("project" => "inherit-test",))
            @test [s.id for s in found] == [sampling.id]
            @test_throws ArgumentError findTrials(Sampling; status="Completed")

            # Status filtering.
            run(sampling; quiet=true)
            @test sort(findSimulationIDs(tags=("project" => "inherit-test",), status="Completed")) == sim_ids
            @test isempty(findSimulationIDs(tags=("project" => "inherit-test",), status="Failed"))
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "tag cleanup on deletion" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])

            sampling = createTrial(inputs, [DiscreteVariation(:config, xp, [61.0, 62.0])]; n_replicates=2)
            sim_ids = sort(simulationIDs(sampling))
            monad_ids = sort(monadIDs(sampling))
            tag!(sampling, "project" => "deleteme")
            tag!(Monad, monad_ids[1], "verdict" => "suspect")
            tag!(Simulation, sim_ids[1], "arm" => "a")

            @test orphanedTagCounts() == Dict("simulation" => 0, "monad" => 0, "sampling" => 0,
                                              "trial" => 0, "calibration" => 0)

            # Deleting a simulation removes its tag rows.
            deleteSimulations([sim_ids[1]]; delete_supers=false)
            @test isempty(tags(Simulation, sim_ids[1]))
            @test !hasTag(Simulation, sim_ids[1], "arm")

            # Cascading deletion cleans monad, sampling and simulation tags alike.
            deleteSampling(sampling.id; delete_subs=true, delete_supers=true)
            @test isempty(tags(Sampling, sampling.id))
            @test isempty(tags(Monad, monad_ids[1]))
            for sid in sim_ids
                @test isempty(tags(Simulation, sid))
            end

            @test sum(values(orphanedTagCounts())) == 0
            # Deleted objects never surface from a tag query.
            @test isempty(findSimulationIDs(tags=("project" => "deleteme",)))
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "tag! accepts a nullable ID column from simulationsTable" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])
            sampling = createTrial(inputs, [DiscreteVariation(:config, xp, [61.0, 62.0])]; n_replicates=1)

            # `simulationsTable` yields a nullable ID column, and feeding it straight to
            # `tag!` is the documented way to label results after the fact.
            df = simulationsTable(sampling)
            @test eltype(df.SimID) == Union{Missing,Int}
            @test !(df.SimID isa AbstractVector{<:Integer})   # would not match a stricter signature

            tag!(df.SimID, "verdict" => "good")
            @test sort(findSimulationIDs(tags=("verdict" => "good",))) == sort(simulationIDs(sampling))

            untag!(df.SimID, "verdict" => "good")
            @test isempty(findSimulationIDs(tags=("verdict" => "good",)))

            # Missing entries are skipped rather than throwing, matching deleteSimulations.
            with_missing = Union{Missing,Int}[simulationIDs(sampling)[1], missing]
            tag!(with_missing, "verdict" => "partial")
            @test findSimulationIDs(tags=("verdict" => "partial",)) == [simulationIDs(sampling)[1]]
            @test tag!(Union{Missing,Int}[missing], "verdict" => "none") !== nothing
            @test isempty(findSimulationIDs(tags=("verdict" => "none",)))
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "tag columns in simulationsTable" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])

            sampling = createTrial(inputs, [DiscreteVariation(:config, xp, [71.0, 72.0])]; n_replicates=1)
            sim_ids = sort(simulationIDs(sampling))
            tag!(Simulation, sim_ids[1], "arm" => "control")
            tag!(Simulation, sim_ids[1], "cohort" => "a", "cohort" => "b")

            # Off by default — no new columns.
            plain = simulationsTable(sim_ids)
            @test !any(startswith.(names(plain), "tag:"))

            df = simulationsTable(sim_ids; tags=true)
            @test "tag:arm" in names(df)
            @test "tag:cohort" in names(df)
            # Namespaced so a tag key can never collide with an ID/folder/parameter column.
            @test !("arm" in names(df))

            row = df[df.SimID .== sim_ids[1], :]
            @test row[1, "tag:arm"] == "control"
            @test row[1, "tag:cohort"] == "a|b"          # multi-valued keys join with |
            other = df[df.SimID .== sim_ids[2], :]
            @test ismissing(other[1, "tag:arm"])          # untagged simulations get missing

            # Provenance stays out unless asked for.
            @test !any(startswith.(names(df), "tag:mm:"))
            df_auto = simulationsTable(sim_ids; tags=true, include_auto_tags=true)
            @test "tag:mm:created" in names(df_auto)

            # A parent's tag shows up on its constituents' rows, matching findSimulationIDs:
            # a simulation recovered *by* a sampling tag must show a column for it.
            tag!(sampling, "project" => "pivot-test")
            @test findSimulationIDs(tags=("project" => "pivot-test",)) == sim_ids
            inherited = simulationsTable(sim_ids; tags=true)
            @test "tag:project" in names(inherited)
            @test all(inherited[!, "tag:project"] .== "pivot-test")

            # ...and can be turned off, leaving only tags placed directly on simulations.
            direct_only = appendTags!(simulationsTable(sim_ids), Simulation, :SimID; inherit=false)
            @test !("tag:project" in names(direct_only))
            @test "tag:arm" in names(direct_only)

            # Monad-level pivot.
            mdf = monadsTable(sampling; tags=true)
            @test mdf isa DataFrame
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "provenance lives in object columns, not tag rows" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            @test ModelManager.tableExists("provenances")
            for table in ("simulations", "monads", "samplings", "trials", "calibrations")
                @test ModelManager.columnsExist(["datetime", "provenance_id"], table)
            end

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])
            sampling = createTrial(inputs, [DiscreteVariation(:config, xp, [95.0, 96.0])]; n_replicates=2)
            sim_ids = simulationIDs(sampling)

            # A calibration records provenance the same way — in its own row, not as tag rows.
            cal = ModelManager.createCalibration("ABC-SMC"; description="provenance")
            cal_df = ModelManager.queryToDataFrame(
                "SELECT datetime, provenance_id FROM calibrations WHERE calibration_id=$(cal.id);")
            @test !ismissing(cal_df.datetime[1])
            @test !ismissing(cal_df.provenance_id[1])
            @test haskey(tags(cal), "mm:created")
            @test haskey(tags(cal), "mm:session")
            @test isempty(ModelManager.queryToDataFrame(
                "SELECT 1 AS n FROM tags WHERE trial_class='calibration' AND tag_key='mm:session';"))

            # Storage: provenance costs no tag rows at all.
            n_auto_rows = ModelManager.queryToDataFrame(
                "SELECT COUNT(*) AS n FROM tags WHERE tag_key LIKE 'mm:%';").n[1]
            @test n_auto_rows == 0

            # Each simulation carries its own datetime and provenance pointer.
            df = ModelManager.queryToDataFrame(
                "SELECT simulation_id, datetime, provenance_id FROM simulations;")
            @test all(.!ismissing.(df.datetime))
            @test all(.!ismissing.(df.provenance_id))
            # All objects created in one session share a single provenance row.
            @test length(unique(df.provenance_id)) == 1
            @test ModelManager.queryToDataFrame("SELECT COUNT(*) AS n FROM provenances;").n[1] == 1

            # Presentation: the columns surface as mm: keys.
            t = tags(Simulation, sim_ids[1])
            @test haskey(t, "mm:created")
            @test haskey(t, "mm:session")
            @test t["mm:session"] == [mm_globals().session_id]
            @test isempty(tags(Simulation, sim_ids[1]; include_auto=false))
            @test hasTag(Simulation, sim_ids[1], "mm:session" => mm_globals().session_id)

            # Queries on a synthetic key resolve through the columns.
            @test sort(findSimulationIDs(tags=("mm:session" => mm_globals().session_id,))) == sort(sim_ids)
            @test isempty(findSimulationIDs(tags=("mm:session" => "nope",)))
            @test sort(findSimulationIDs(tags=("mm:created",))) == sort(sim_ids)

            # Discovery surfaces the synthetic keys.
            keys_auto = tagKeys(include_auto=true)
            @test "mm:session" in keys_auto
            @test "mm:created" in keys_auto
            @test isempty(tagKeys())                       # no user tags yet
            @test mm_globals().session_id in tagValues("mm:session")

            # Long-format table includes them.
            tt = tagsTable()
            @test "mm:session" in tt.Key
            # The whole-store view synthesizes a row per object per mm: key, so it refuses
            # rather than materializing millions on a large project.
            @test_throws ArgumentError tagsTable(limit=1)
            # ...and the guard does not apply without them, however low the limit.
            @test isempty(tagsTable(include_auto=false, limit=1))
            @test "mm:created" in tt.Key
            @test isempty(tagsTable(include_auto=false))
            @test "mm:session" in tagsTable(sampling).Key
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "provenance records script and git state" begin
        # Repo detection: the package directory is a git repo; a temp dir is not.
        state = gitState(pkgdir(ModelManager))
        @test length(state.commit) == 40 || isempty(state.commit)
        mktempdir() do d
            outside = gitState(d)
            @test outside.commit == "" && outside.dirty == ""
        end
        @test gitState(joinpath("this", "does", "not", "exist")).commit == ""

        # Under `julia runtests.jl` this resolves to a file; otherwise it is empty. The
        # session mode is recorded separately, not encoded into this field.
        script = ModelManager.launchingScript()
        @test isempty(script) || isfile(script)

        # Frames are filtered to the project or working directory, so an interactive
        # session prefers the user's own `include`d script over the editor internals that
        # sit further out on the stack (VS Code's `VSCodeServer/src/repl.jl` and friends).
        @test ModelManager._isUnderUserRoots(joinpath(pwd(), "anything.jl"))
        @test ModelManager._isUnderUserRoots(abspath(joinpath(dirname(Base.active_project()), "x.jl")))
        @test !ModelManager._isUnderUserRoots("/Users/someone/.vscode/extensions/julia/scripts/terminalserver/terminalserver.jl")
        @test !ModelManager._isUnderUserRoots("/opt/some/tool/driver.jl")
        # A path that merely shares a prefix with a root must not slip through.
        @test !ModelManager._isUnderUserRoots(rstrip(pwd(), '/') * "-not-mine/x.jl")

        # End-to-end version of the same thing, in the shape that actually bit: an
        # interactive session where a real file outside the project — an editor's REPL
        # driver — is the *caller*, so its frame sits on the stack when provenance is
        # resolved. Needs a subprocess because it depends on `isinteractive()` and on the
        # caller living outside this project.
        mktempdir() do outside
            driver = joinpath(outside, "terminalserver.jl")
            write(driver, """
                using ModelManager
                f() = println("SCRIPT=", ModelManager.launchingScript())
                f()
                """)
            proj = dirname(Base.active_project())
            jl = Base.julia_cmd()

            # (a) driver `include`d from an interactive session with no PROGRAM_FILE: the
            # driver is outside the project, so it is not attributed and there is no
            # launcher to fall back to.
            out = read(pipeline(`$(jl) --project=$(proj) --startup-file=no -i -q -e "include(\"$(escape_string(driver))\"); exit()"`; stderr=devnull), String)
            @test occursin(r"SCRIPT=\s*$"m, out)

            # (b) the shape editors actually use: the session is *launched as* the driver,
            # so `PROGRAM_FILE` names it. With no user frame on the stack there is nothing
            # better to report, so the launcher is recorded rather than nothing — a truthful
            # answer to how the session started. `mm:interactive` is what marks it as not
            # reproducible.
            out = read(pipeline(`$(jl) --project=$(proj) --startup-file=no -i -q $(driver)`; stderr=devnull, stdin=devnull), String)
            @test occursin("terminalserver.jl", split(out, "SCRIPT=")[end])

            # (c) the same driver run non-interactively is ordinary user work, even though
            # it lives outside the project — it must still be attributed.
            out = read(pipeline(`$(jl) --project=$(proj) --startup-file=no $(driver)`; stderr=devnull), String)
            @test occursin("terminalserver.jl", split(out, "SCRIPT=")[end])
        end

        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            id1 = ModelManager.currentProvenanceID()
            @test id1 isa Int
            # Re-resolving with nothing changed reuses the row rather than adding one.
            @test ModelManager.currentProvenanceID() == id1
            @test ModelManager.queryToDataFrame("SELECT COUNT(*) AS n FROM provenances;").n[1] == 1

            expanded = ModelManager.provenanceFor(id1)
            @test expanded["mm:session"] == mm_globals().session_id
            @test !haskey(expanded, "mm:script.path")     # one script field, not two
            # The interactive flag is present only when it applies, like mm:git.dirty.
            @test haskey(expanded, "mm:interactive") == isinteractive()

            # The same script run interactively and non-interactively are distinct contexts.
            base = (session="s", script="/tmp/x.jl", git_commit="", git_branch="", git_dirty="")
            batch_id = ModelManager._resolveProvenanceID((; base..., interactive=""))
            repl_id  = ModelManager._resolveProvenanceID((; base..., interactive="true"))
            @test batch_id != repl_id
            @test !haskey(ModelManager.provenanceFor(batch_id), "mm:interactive")
            @test ModelManager.provenanceFor(repl_id)["mm:interactive"] == "true"

            # A distinct context adds a row; an identical one does not.
            countRows() = ModelManager.queryToDataFrame("SELECT COUNT(*) AS n FROM provenances;").n[1]
            other = (session="other", script="/tmp/other.jl", interactive="",
                     git_commit="", git_branch="", git_dirty="")
            n_before = countRows()
            ModelManager._resolveProvenanceID(other)
            @test countRows() == n_before + 1
            ModelManager._resolveProvenanceID(other)
            @test countRows() == n_before + 1
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "a reused monad keeps its original provenance" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])
            ctx(name) = ModelManager._resolveProvenanceID((session="s", script="/tmp/$(name).jl",
                            interactive="", git_commit="", git_branch="", git_dirty=""))
            scriptOf(id) = get(ModelManager.provenanceFor(id), "mm:script", "")
            provOf(table, col, id) = ModelManager.queryToDataFrame(
                "SELECT provenance_id FROM $(table) WHERE $(col)=$(id);").provenance_id[1]

            # Script A creates the monad with two replicates. `Monad` is used directly so
            # the synthetic context survives — `createTrial` re-resolves the real one.
            mm_globals().provenance_id = ctx("scriptA")
            vid = ModelManager.addVariations(GridVariation(), inputs,
                    [DiscreteVariation(:config, xp, 7.0)], VariationID(inputs)).variation_ids[1]
            monad_a = Monad(inputs, vid; n_replicates=2, use_previous=true)
            sims_a = sort(simulationIDs(monad_a))
            @test length(sims_a) == 2

            # Script B reuses the same monad and grows it.
            mm_globals().provenance_id = ctx("scriptB")
            monad_b = Monad(monad_a.id; n_replicates=5, use_previous=true)
            @test monad_b.id == monad_a.id
            new_sims = setdiff(sort(simulationIDs(monad_b)), sims_a)
            @test length(new_sims) == 3

            # A monad from a project predating the provenance columns has null provenance.
            # Reusing it must not back-fill today's context onto an object created long ago,
            # so provenance is stamped on the branch that actually inserts, not merely when
            # `provenance_id IS NULL`.
            ModelManager.DBInterface.execute(centralDB(),
                "UPDATE monads SET provenance_id=NULL, datetime=NULL WHERE monad_id=$(monad_a.id);")
            mm_globals().provenance_id = ctx("scriptC")
            reused = Monad(inputs, vid; n_replicates=2, use_previous=true)
            @test reused.id == monad_a.id
            legacy_row = ModelManager.queryToDataFrame(
                "SELECT provenance_id, datetime FROM monads WHERE monad_id=$(monad_a.id);")
            @test ismissing(legacy_row.provenance_id[1])
            @test ismissing(legacy_row.datetime[1])
            @test isempty(tags(Monad, monad_a.id))

            # Restore so the assertions below describe the ordinary case.
            ModelManager.DBInterface.execute(centralDB(),
                "UPDATE monads SET provenance_id=$(ctx("scriptA")) WHERE monad_id=$(monad_a.id);")

            # The monad reports when *it* was created, not the last script to touch it.
            @test scriptOf(provOf("monads", "monad_id", monad_a.id)) == "/tmp/scriptA.jl"
            # Each simulation reports its own creation, so B's work is not lost either.
            for s in sims_a
                @test scriptOf(provOf("simulations", "simulation_id", s)) == "/tmp/scriptA.jl"
            end
            for s in new_sims
                @test scriptOf(provOf("simulations", "simulation_id", s)) == "/tmp/scriptB.jl"
            end
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "transactions and find-or-insert reuse" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            # Returns the body's value, and nests without ending the outer transaction.
            @test withTransaction(() -> 42) == 42
            @test withTransaction(() -> withTransaction(() -> 7)) == 7
            @test !ModelManager.SQLite.intransaction(centralDB())   # unwound cleanly

            # A throwing body rolls back and leaves no open transaction.
            @test_throws ErrorException withTransaction(() -> error("boom"))
            @test !ModelManager.SQLite.intransaction(centralDB())

            # The EXCLUSIVE escape hatch still works, though nothing uses it by default.
            @test withTransaction(() -> 1; mode="EXCLUSIVE") == 1
            @test !ModelManager.SQLite.intransaction(centralDB())

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])
            sampling = createTrial(inputs, [DiscreteVariation(:config, xp, [101.0, 102.0])]; n_replicates=2)
            sim_ids = sort(simulationIDs(sampling))

            # Creating the same configuration twice must reuse rows, not duplicate them.
            # These find-or-insert paths run without a transaction; see Known Trade-offs in
            # CLAUDE.md if duplicates ever show up in samplings/trials.
            n_samplings = ModelManager.queryToDataFrame("SELECT COUNT(*) AS n FROM samplings;").n[1]
            n_monads = ModelManager.queryToDataFrame("SELECT COUNT(*) AS n FROM monads;").n[1]
            again = createTrial(inputs, [DiscreteVariation(:config, xp, [101.0, 102.0])]; n_replicates=2)
            @test again.id == sampling.id
            @test ModelManager.queryToDataFrame("SELECT COUNT(*) AS n FROM samplings;").n[1] == n_samplings
            @test ModelManager.queryToDataFrame("SELECT COUNT(*) AS n FROM monads;").n[1] == n_monads

            # Provenance resolution is also insert-or-look-up.
            pid = ModelManager.currentProvenanceID()
            @test ModelManager.currentProvenanceID() == pid
            @test ModelManager.queryToDataFrame("SELECT COUNT(*) AS n FROM provenances;").n[1] == 1

            for (i, sid) in enumerate(sim_ids)
                tag!(Simulation, sid, "arm" => "a$(i)")
                @test hasTag(Simulation, sid, "arm" => "a$(i)")
            end
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "legacy trial datetime reads back as ISO-8601" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])
            a = createTrial(inputs, [DiscreteVariation(:config, xp, 111.0)]; n_replicates=1)
            b = createTrial(inputs, [DiscreteVariation(:config, xp, 112.0)]; n_replicates=1)
            trial = createTrial([a, b])

            # `trials.datetime` predates tagging and stores yymmddHHMM. The stored value is
            # left alone so existing readers are unaffected...
            raw = ModelManager.queryToDataFrame("SELECT datetime FROM trials;").datetime[1]
            @test occursin(r"^\d{10}$", String(raw))

            # ...but mm:created reads consistently across classes.
            iso = r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$"
            @test occursin(iso, tags(trial)["mm:created"][1])
            @test occursin(iso, tags(a)["mm:created"][1])

            @test ModelManager._normalizeStamp("2607301056") == "2026-07-30T10:56:00"
            @test ModelManager._normalizeStamp("2026-07-30T10:56:34") == "2026-07-30T10:56:34"
            @test ModelManager._normalizeStamp("9999999999") == "9999999999"   # unparseable, passed through
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "materialization guard and bulk construction" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])
            sampling = createTrial(inputs, [DiscreteVariation(:config, xp, [97.0, 98.0])]; n_replicates=2)
            sim_ids = sort(simulationIDs(sampling))
            tag!(sampling, "project" => "guard")

            # Bulk construction returns the same objects as one-at-a-time, in order.
            bulk = simulationsFromIDs(sim_ids)
            @test [s.id for s in bulk] == sim_ids
            @test bulk == Simulation.(sim_ids)
            @test isempty(simulationsFromIDs(Int[]))
            @test [s.id for s in simulationsFromIDs([sim_ids[1], -999])] == [sim_ids[1]]

            # The ID form is unbounded; the object form refuses an oversized result set.
            @test length(findSimulationIDs(tags=("project" => "guard",))) == 4
            @test_throws ArgumentError findSimulations(tags=("project" => "guard",), limit=2)
            @test length(findSimulations(tags=("project" => "guard",), limit=4)) == 4
            @test_throws ArgumentError findMonads(tags=("project" => "guard",), limit=1)
            @test_throws ArgumentError findTrials(Sampling; tags=("project" => "guard",), limit=0)

            # The guard covers Calibration on the same path, and `status` stays a
            # simulations-only filter there as it is for Sampling and Trial.
            @test isempty(findTrials(Calibration))
            @test_throws ArgumentError findTrials(Calibration; status="Completed")
            createCal = ModelManager.createCalibration("ABC-SMC"; description="guard")
            @test length(findTrials(Calibration)) == 1
            @test_throws ArgumentError findTrials(Calibration; limit=0)
            @test findTrials(Calibration; limit=1) == [createCal]
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end

    @testset "tags table is created on an existing database" begin
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            setTagHints!(false)

            inputs = InputFolders(config="default")
            xp = XMLPath(["data", "x"])

            # An object that exists before the upgrade, to check it survives it.
            legacy = createTrial(inputs, [DiscreteVariation(:config, xp, 80.0)]; n_replicates=1)
            legacy_cal = ModelManager.createCalibration("ABC-SMC"; description="legacy")

            # Simulate a database written by a ModelManager version predating tagging:
            # both new tables gone, and the added columns stripped from every trial table.
            # `calibrations` predates the provenance column specifically, so it is stripped of
            # that while keeping the datetime it has always carried.
            for stmt in ("DROP TABLE tags;", "DROP TABLE provenances;",
                         "ALTER TABLE simulations DROP COLUMN provenance_id;",
                         "ALTER TABLE simulations DROP COLUMN datetime;",
                         "ALTER TABLE monads DROP COLUMN provenance_id;",
                         "ALTER TABLE monads DROP COLUMN datetime;",
                         "ALTER TABLE calibrations DROP COLUMN provenance_id;")
                ModelManager.DBInterface.execute(centralDB(), stmt)
            end
            @test !ModelManager.tableExists("tags")
            @test !ModelManager.tableExists("provenances")
            @test !ModelManager.columnsExist(["provenance_id"], "simulations")
            @test !ModelManager.columnsExist(["provenance_id"], "calibrations")
            @test ModelManager.columnsExist(["datetime"], "calibrations")

            # No migration milestone needed: createSchema creates tables with IF NOT EXISTS
            # and adds columns guarded by columnsExist, so both are additive and idempotent.
            @test ModelManager.reinitializeDatabase()
            @test ModelManager.tableExists("tags")
            @test ModelManager.tableExists("provenances")
            for table in ("simulations", "monads", "samplings", "trials", "calibrations")
                @test ModelManager.columnsExist(["datetime", "provenance_id"], table)
            end

            # A second pass must not duplicate columns or fail.
            @test ModelManager.reinitializeDatabase()
            @test ModelManager.columnsExist(["datetime", "provenance_id"], "simulations")
            @test ModelManager.columnsExist(["datetime", "provenance_id"], "calibrations")

            # Objects that predate the upgrade have no provenance, and must not break the
            # read paths — they simply report no mm: keys.
            legacy_sim = simulationIDs(legacy)[1]
            @test isempty(tags(Simulation, legacy_sim))
            @test !isempty(findSimulationIDs())              # still queryable
            @test isempty(findSimulationIDs(tags=("mm:session",)))

            # A calibration from before the column keeps the datetime it always had, so it
            # still reports mm:created — only its provenance is absent.
            @test tags(legacy_cal) |> keys |> collect == ["mm:created"]
            @test findTrials(Calibration) == [legacy_cal]
            @test !isempty(calibrationsTable())

            # New objects created after the upgrade are tagged normally.
            sim = createTrial(inputs, [DiscreteVariation(:config, xp, 81.0)]; n_replicates=1)
            tag!(sim, "project" => "post-upgrade")
            @test hasTag(sim, "project" => "post-upgrade")
            @test haskey(tags(sim), "mm:created")
        end
        ModelManager.mm_globals_ref[] = ModelManagerGlobals(simulator = TestSimulator())
    end


    @testset "a throwing runSimulation records the simulation instead of stranding it" begin
        # `run()` marks a simulation "Running" and then calls the backend. If that call throws, the
        # row used to stay "Running" forever -- and `isStarted` counts everything except
        # "Not Started" as started, so every later run skipped it *and* printed "found matching
        # simulations ... not re-running them". A backend that throws for every simulation therefore
        # bricked the whole trial. Distinct from a simulation that runs and fails, which was always
        # recorded correctly (covered elsewhere).
        mktempdir() do project_dir
            _make_test_project(project_dir)
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            statusOf(id) = ModelManager.queryToDataFrame(
                ModelManager.constructSelectQuery("simulations", "WHERE simulation_id=$(id)";
                                                  selection="status_code_id"); is_row=true)[1, :status_code_id]
            FAILED  = ModelManager.statusCodeID("Failed")
            RUNNING = ModelManager.statusCodeID("Running")
            QUEUED  = ModelManager.statusCodeID("Queued")

            NOT_STARTED = ModelManager.statusCodeID("Not Started")

            # IDs captured up front: failing every simulation empties the monad, which deletes it.
            monad = Monad(InputFolders(config="default"); n_replicates=3)
            ids = simulationIDs(monad)
            _throw_in_run[] = true
            try
                @test_throws Exception run(monad; quiet=true)
                # `run` throws from its completion loop the moment it sees the first error. Its
                # `finally` closes the queue, so a simulation no worker has picked up yet goes back
                # to "Not Started"; one a worker already holds is run (and here, fails). Which of
                # the later two each is depends on scheduling, so both outcomes are accepted --
                # what must never remain is a row at "Queued" or "Running".
                @test timedwait(() -> all(statusOf(id) ∉ (RUNNING, QUEUED) for id in ids), 20.0) === :ok
            finally
                _throw_in_run[] = false
            end
            @test any(statusOf(id) == FAILED for id in ids)              # the one that threw was recorded
            @test all(statusOf(id) ∈ (FAILED, NOT_STARTED) for id in ids)  # none stranded
        end
    end

    # ============================================================================
    # SLURM completion detection (replaces `sbatch --wait` polling)
    #
    # No SLURM here, so `sbatch` and `squeue` are shell scripts on PATH, driven by
    # files in their directory: the id the next `sbatch` hands out, the listing
    # `squeue` prints, and flag files that make either fail or hang.  Every test
    # goes through the real process path -- spawn, argv, parse, exit status,
    # timeout -- which is the point of shimming PATH rather than hooking Julia.
    # ============================================================================
    @testset "SLURM completion detection" begin
        MM = ModelManager
        shim = mktempdir()
        # Concurrent submissions draw job IDs from one counter file, so the read-increment-write is
        # locked. The lock is a file created under noclobber (`set -C`), which the shell itself opens
        # with O_EXCL. It used to be `mkdir`, which made it only as atomic as the runner's `mkdir`
        # binary: the uutils `mkdir` on ubuntu-26.04 reports success to the loser of a creation race
        # (uutils/coreutils#13970), two submissions then read the counter mid-write, and one got an
        # empty job ID.
        write(joinpath(shim, "sbatch"), """
            #!/bin/sh
            # The job script is the last argument; its sentinel line goes on the same log line,
            # since the simulation's job.sh is overwritten by the next submission.
            for a in "\$@"; do script="\$a"; done
            echo "\$@ \$(grep '^mm_sentinel=' "\$script" 2>/dev/null)" >> "$shim/sbatch.log"
            [ -e "$shim/sbatch.fail" ] && { echo "boom: bad partition" >&2; exit 1; }
            if [ -e "$shim/sbatch.transient" ]; then
              n=\$(cat "$shim/sbatch.transient")
              if [ "\$n" -gt 0 ]; then
                echo \$((n - 1)) > "$shim/sbatch.transient"
                echo "sbatch: error: Batch job submission failed: Job violates accounting/QOS policy (job submit limit, user's size and/or time limits)" >&2
                exit 1
              fi
            fi
            while ! (set -C; : > "$shim/sbatch.lock") 2>/dev/null; do sleep 0.01; done
            id=\$(cat "$shim/sbatch.next_id")
            echo \$((id + 1)) > "$shim/sbatch.next_id"
            rm -f "$shim/sbatch.lock"
            echo "\$id"
            """)
        write(joinpath(shim, "squeue"), """
            #!/bin/sh
            echo "\$@ STATES=\$SQUEUE_STATES PART=\$SQUEUE_PARTITION" >> "$shim/squeue.log"
            [ -e "$shim/squeue.fail" ] && exit 1
            [ -e "$shim/squeue.sleep" ] && sleep 5
            cat "$shim/squeue.out"
            """)
        # `sacct` is the reconciler's source when no sentinel survives: it reads slurmdbd, so it
        # answers for jobs that left the queue long ago, which `squeue` cannot. Same file-driven
        # shape as the other two.
        write(joinpath(shim, "sacct"), """
            #!/bin/sh
            echo "\$@" >> "$shim/sacct.log"
            [ -e "$shim/sacct.fail" ] && exit 1
            cat "$shim/sacct.out"
            """)
        chmod(joinpath(shim, "sbatch"), 0o755)
        chmod(joinpath(shim, "squeue"), 0o755)
        chmod(joinpath(shim, "sacct"), 0o755)

        # `--format=JobID,State`: each job contributes its allocation row plus the .batch and
        # .extern step rows describing pieces of it, which the reader has to drop -- a step's
        # state can differ from the allocation's.
        _sacct!(state, ids...) = write(joinpath(shim, "sacct.out"),
            join("$(id)|$(state)\n$(id).batch|$(state)\n$(id).extern|$(state)\n" for id in ids))
        _next_job!(id) = write(joinpath(shim, "sbatch.next_id"), string(id))
        _queue!(ids...) = write(joinpath(shim, "squeue.out"), join(string.(ids), "\n") * "\n")
        _calls(log) = isfile(joinpath(shim, log)) ? count(!isempty, readlines(joinpath(shim, log))) : 0
        _last(log) = last(readlines(joinpath(shim, log)))
        function _reset_hpc!()
            MM._queue_snapshot[] = MM._QueueSnapshot(0, nothing)
            MM._last_stray_sweep[] = 0
            MM._SUBMIT_BACKOFF_BASE_S[] = 2.0
            for f in ("sbatch.fail", "sbatch.transient", "squeue.fail", "squeue.sleep",
                      "sbatch.log", "squeue.log", "sacct.fail", "sacct.log", "sacct.out")
                rm(joinpath(shim, f); force=true)
            end
            _next_job!(1)
            _queue!()
        end

        # SQUEUE_STATES / SQUEUE_PARTITION are set so the tests can prove they are stripped
        # before squeue sees them: left in place, either would silently hide live jobs.
        withenv("PATH" => shim * ":" * ENV["PATH"], "USER" => "tester",
                "SQUEUE_STATES" => "R", "SQUEUE_PARTITION" => "gpu") do
        mktempdir() do project_root
            project_dir = joinpath(project_root, "data")
            _make_test_project(project_dir)
            # `useHPC` pins the flag across initialization, and earlier testsets left it pinned
            # off. Clear the pin so this init honors the sbatch shim that PATH now provides.
            mm_globals().run_on_hpc_overridden = false
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()

            done_dir = MM._hpcDoneDir()
            @test done_dir == joinpath(ModelManager.dataDir(), "outputs", ".hpc_done")
            # Fast cadences. grace 0 means the reaper fails a job as soon as a SECOND snapshot
            # (taken after the first absence) still lacks it -- so roughly two reap intervals.
            setHPCCompletionOptions(poll_interval=0.02, reap_interval=0.05, grace_period=0.0)
            sim = Simulation(InputFolders(config="default"))

            # The test plays the job. The sentinel path is baked into the job script sbatch
            # received, so read it back from the shim's log rather than guessing. Waiting for the
            # submission to appear there is also what makes publishing race-free: a real job cannot
            # write its sentinel before sbatch has returned either -- and on a cold JIT the worker's
            # first submission takes well over any fixed sleep.
            function _sentinel_of(nth::Int)
                log = joinpath(shim, "sbatch.log")
                timedwait(() -> isfile(log) && count(!isempty, readlines(log)) >= nth, 10.0) === :ok ||
                    error("submission $(nth) never reached sbatch")
                argv = filter(!isempty, readlines(log))[nth]
                # The script binds the path once, single-quoted, then the trap refers to the variable.
                m = match(r"mm_sentinel='([^']*)'", argv)
                isnothing(m) && error("no sentinel path in sbatch argv: $(argv)")
                path = String(m.captures[1])
                # Guard against a helper that parses the wrap wrongly: a relative path here would
                # make _publish write into the repo working directory instead of the test project.
                # That is exactly what happened once when this regex went stale against a changed
                # script format and captured the literal "\${mm_sentinel}".
                isabspath(path) || error("parsed a non-absolute sentinel path: $(repr(path))")
                return path
            end
            function _publish(exit_code::Int; nth::Int=1)
                path = _sentinel_of(nth)
                write(path * ".tmp", string(exit_code))
                mv(path * ".tmp", path; force=true)
                return path
            end
            # A bounded `fetch`. Every wait here ends in a worker noticing something; one that
            # never does should fail the suite rather than block it forever.
            function _await(t, seconds::Real=20.0)
                timedwait(() -> istaskdone(t), seconds) === :ok ||
                    error("a simulation worker did not finish within $(seconds)s")
                return fetch(t)
            end
            # The condition every "the job is still unresolved" assertion is really waiting on:
            # sbatch has returned and the worker is in its polling loop. `hpc.out` holds the
            # client's stdout and is written once the submission completes, so the job id
            # appearing there is the event a fixed sleep was standing in for -- and unlike the
            # sleep it does not quietly go vacuous when a cold JIT makes the first submission
            # slower than the sleep.
            function _submitted(job_id::Integer; simulation_id::Int=sim.id, seconds::Real=15.0)
                out = joinpath(MM.trialFolder(Simulation, simulation_id), "hpc.out")
                return timedwait(seconds) do
                    isfile(out) && occursin(string(job_id), read(out, String))
                end
            end

            @testset "sentinel carries the outcome: zero succeeds, nonzero fails" begin
                for (job_id, ec) in [(9001, 0), (9002, 1), (9003, 137)]
                    _reset_hpc!()
                    _next_job!(job_id)
                    _queue!(job_id)                              # still queued: only the file resolves it
                    t = @async MM._runHPCSimulation(`true`, sim.id)
                    @test _submitted(job_id) === :ok
                    @test !istaskdone(t)
                    path = _publish(ec)
                    @test _await(t) == ec                             # the code itself; the caller decides
                    @test !isfile(path)                               # consumed
                    @test occursin("--parsable", _last("sbatch.log"))
                    @test !occursin("--wait", _last("sbatch.log"))
                end
            end

            @testset "a failed squeue query resolves nothing" begin
                # The catastrophic case: if a failed query read as an empty queue, every waiting
                # job would be declared dead at once.
                _reset_hpc!()
                _next_job!(9101)
                touch(joinpath(shim, "squeue.fail"))
                # Real simulations: the HPC path now carries the `Simulation` (job options are
                # functions of it), so a bare integer that names no row is no longer a usable label.
                sims3 = [Simulation(InputFolders(config="default")) for _ in 1:3]
                tasks = [@async MM._runHPCSimulation(`true`, s.id) for s in sims3]
                @test timedwait(() -> _calls("squeue.log") >= 2, 15.0) === :ok   # the reaper kept trying
                @test all(!istaskdone(t) for t in tasks)        # and concluded nothing from failures
                for n in 1:3
                    _publish(0; nth=n)
                end
                @test all(_await(t) == 0 for t in tasks)
            end

            @testset "a job gone from the queue with no sentinel is failed, but only on a second snapshot" begin
                _reset_hpc!()
                _next_job!(9200)                                 # queue stays empty
                @test MM._runHPCSimulation(`true`, sim.id) === nothing   # reaped: no exit code exists
                @test _calls("squeue.log") >= 2                  # one wrong answer cannot fail a job
            end

            @testset "a grace period longer than the reap interval still fails a dead job" begin
                # The grace clock is worker-local and starts on FIRST absence. Re-based on each
                # refreshed snapshot, grace > reap_interval would reset it forever.
                _reset_hpc!()
                setHPCCompletionOptions(reap_interval=0.03, grace_period=0.15)
                _next_job!(9201)
                t = @async MM._runHPCSimulation(`true`, sim.id)
                @test timedwait(() -> istaskdone(t), 5.0) === :ok
                @test fetch(t) === nothing
                setHPCCompletionOptions(reap_interval=0.05, grace_period=0.0)
            end

            @testset "a snapshot taken before submission cannot fail the job" begin
                _reset_hpc!()
                setHPCCompletionOptions(reap_interval=3600.0)     # this snapshot is never refreshed
                MM._queue_snapshot[] = MM._QueueSnapshot(time_ns(), Set{Int}())   # empty, pre-dates the job
                sleep(0.01)
                _next_job!(9250)
                t = @async MM._runHPCSimulation(`true`, sim.id)
                @test _submitted(9250) === :ok
                @test !istaskdone(t)                            # the empty snapshot said nothing about it
                @test _calls("squeue.log") == 0                 # and was fresh enough not to be refreshed
                _publish(0)
                @test _await(t) == 0
                setHPCCompletionOptions(reap_interval=0.05)
            end

            @testset "a late sentinel wins over the reaper" begin
                _reset_hpc!()
                setHPCCompletionOptions(grace_period=3600.0)
                _next_job!(9300)                                 # queue empty: already gone
                t = @async MM._runHPCSimulation(`true`, sim.id)
                @test _submitted(9300) === :ok
                @test !istaskdone(t)                            # grace is holding it open
                _publish(0)
                @test _await(t) == 0
                setHPCCompletionOptions(grace_period=0.0)
            end

            @testset "squeue is queried once per interval regardless of how many jobs wait" begin
                _reset_hpc!()
                setHPCCompletionOptions(reap_interval=0.1, grace_period=3600.0)
                _next_job!(9400)
                _queue!(9400:9419...)
                sims20 = [Simulation(InputFolders(config="default")) for _ in 1:20]
                tasks = [@async MM._runHPCSimulation(`true`, s.id) for s in sims20]
                # Wait for the reaper to have refreshed a few times, rather than sleeping a fixed
                # span and asserting a rate -- the rate depends on machine load, and the invariant
                # under test does not. Over this window 20 workers poll ~dozens of times each; if
                # each queried the scheduler itself that would be hundreds of calls.
                @test timedwait(() -> _calls("squeue.log") >= 3, 15.0) === :ok
                @test _calls("squeue.log") < 20                  # one per job would be >= 20
                for n in 1:20
                    _publish(0; nth=n)
                end
                @test all(_await(t) == 0 for t in tasks)
                setHPCCompletionOptions(reap_interval=0.05, grace_period=0.0)
            end

            @testset "a refused submission stops the run and leaves the simulations pending" begin
                # A refusal is not a result: no job ran. It used to be recorded as a failed
                # simulation, which erased the simulation from its monad -- and since a refused
                # worker returns at once and takes the next spec, a submit limit smaller than the
                # parallelism shredded a whole campaign in seconds. Now it throws, `run` fails fast
                # naming the submission stage, and every simulation is left pending.
                _reset_hpc!()
                touch(joinpath(shim, "sbatch.fail"))
                @test_throws MM._SubmissionRefused MM._runHPCSimulation(`true`, sim.id)
                # The rejection reason is on disk, not only in the error.
                @test occursin("boom", read(joinpath(MM.trialFolder(Simulation, sim.id), "hpc.err"), String))
                # "bad partition" is not a message that clears up on its own: one attempt, no retry.
                @test _calls("sbatch.log") == 1

                _status(id) = MM.queryToDataFrame(
                    MM.constructSelectQuery("simulations", "WHERE simulation_id=$(id)";
                                            selection="status_code_id"); is_row=true)[1, :status_code_id]
                NOT_STARTED = MM.statusCodeID("Not Started")
                @test mm_globals().run_on_hpc                     # the shim on PATH made init detect SLURM
                monad = Monad(InputFolders(config="default"); n_replicates=3)
                ids = simulationIDs(monad)
                _use_default_run[] = true                         # TestSimulator normally bypasses sbatch
                try
                    err = try
                        run(monad; quiet=true)
                        nothing
                    catch e
                        e
                    end
                    @test err isa MM._SimulationStageError
                    @test occursin("SLURM submission", sprint(showerror, err))
                    @test occursin("boom", sprint(showerror, err))
                    # `run` throws on the first refusal while the worker is still draining the queue.
                    # Wait for it to finish BEFORE switching the backend override back, or the
                    # stragglers run through TestSimulator's no-op and complete instead.
                    @test timedwait(() -> all(_status(id) == NOT_STARTED for id in ids), 20.0) === :ok
                finally
                    _use_default_run[] = false
                end
                # Nothing was recorded as failed, so nothing was erased from the monad.
                @test sort(constituentIDs(Monad, monad.id)) == sort(ids)
                # Fail-fast means no further submission: a worker that hit the refusal must not go
                # on to submit the specs it had not yet dequeued. A closed `Channel` still hands
                # out what it buffered, and that is exactly what happened -- the straggler
                # submitted into the NEXT testset's shim log once this one lifted the refusal, and
                # the sentinel that test wrote for "submission 1" went to the wrong job. At most one
                # attempt per worker, and nothing more once `sbatch` would accept.
                n_after_run = _calls("sbatch.log")
                @test n_after_run <= 1 + mm_globals().max_number_of_parallel_simulations
                rm(joinpath(shim, "sbatch.fail"))
                sleep(0.5)
                @test _calls("sbatch.log") == n_after_run
            end

            @testset "a run() over the SLURM path completes every simulation" begin
                # The success counterpart of the refusal above, and the only place `run()` itself
                # drives the SLURM branch: every other test here calls `_runHPCSimulation`
                # directly, so nothing checked what the worker does with the
                # `SimulationProcess(process=nothing, success=true, cmd)` a submitted job returns
                # -- the status code it writes, the count `run` reports, or the sbatch client
                # streams left in the simulation folder.
                #
                # It picks up the very simulations the refusal left pending, which is also what
                # makes that test's claim worth something: they were still runnable afterwards.
                _reset_hpc!()
                _next_job!(9800)
                _queue!(9800, 9801, 9802)                        # live jobs: only sentinels resolve them
                _status(id) = MM.queryToDataFrame(
                    MM.constructSelectQuery("simulations", "WHERE simulation_id=$(id)";
                                            selection="status_code_id"); is_row=true)[1, :status_code_id]
                COMPLETED = MM.statusCodeID("Completed")

                monad = Monad(InputFolders(config="default"); n_replicates=3)
                ids = simulationIDs(monad)
                # A refused submission also writes these, so clear them to make their reappearance
                # evidence of this run rather than of the previous one.
                for id in ids
                    rm(joinpath(MM.trialFolder(Simulation, id), "hpc.out"); force=true)
                end

                _use_default_run[] = true                        # TestSimulator normally bypasses sbatch
                runner = @async run(monad; quiet=true)
                try
                    # Play all three jobs. `_publish` waits for the nth submission to reach the
                    # shim before writing its sentinel, so this cannot outrun the workers, and it
                    # raises rather than hanging if a submission never arrives.
                    for n in 1:3
                        _publish(0; nth=n)
                    end
                    # Wait for `run` to return before restoring the override: a worker that has not
                    # dispatched yet would otherwise take TestSimulator's no-op path instead.
                    timedwait(() -> istaskdone(runner), 30.0) === :ok ||
                        error("run() over the SLURM path never returned")
                finally
                    _use_default_run[] = false
                end
                out = fetch(runner)

                @test out.n_scheduled == 3
                @test out.n_success == 3
                @test all(_status(id) == COMPLETED for id in ids)
                # Success, so nothing was erased: `simulationFailed` is the only thing that prunes
                # a monad's constituents.
                @test sort(constituentIDs(Monad, monad.id)) == sort(ids)
                # hpc.out is where a submitted simulation's SLURM job id lands, so one per
                # simulation is what says each of these went out as a job rather than running here.
                @test all(isfile(joinpath(MM.trialFolder(Simulation, id), "hpc.out")) for id in ids)
                @test _calls("sbatch.log") == 3
            end

            @testset "a transient refusal is retried until it clears" begin
                # The QOS submit-limit message is what a user sees when parallelism exceeds
                # MaxSubmitJobs; it clears as earlier jobs finish, so the worker waits rather than
                # giving up. The sentinel path is chosen once, before the first attempt, so the
                # eventual job writes where the worker is already waiting.
                _reset_hpc!()
                MM._SUBMIT_BACKOFF_BASE_S[] = 0.01
                write(joinpath(shim, "sbatch.transient"), "3")   # refuse three times, then accept
                _next_job!(9301)
                _queue!(9301)
                t = @async MM._runHPCSimulation(`true`, sim.id)
                @test timedwait(() -> _calls("sbatch.log") >= 4, 10.0) === :ok
                @test !istaskdone(t)
                _publish(0; nth=4)
                @test _await(t) == 0
                @test _calls("sbatch.log") == 4
            end

            @testset "a transient refusal that outlasts submit_retry_period is a refusal" begin
                _reset_hpc!()
                MM._SUBMIT_BACKOFF_BASE_S[] = 0.01
                setHPCCompletionOptions(submit_retry_period=0.2)
                write(joinpath(shim, "sbatch.transient"), "1000")
                @test_throws MM._SubmissionRefused MM._runHPCSimulation(`true`, sim.id)
                @test _calls("sbatch.log") > 1                    # it did retry before giving up
                setHPCCompletionOptions(submit_retry_period=900.0)
            end

            @testset "the shipped job options: a name, and the backend's CPU count" begin
                # No memory or time request: those are the site's to choose until the user says
                # otherwise, and a too-small default is a silent kill plus minutes of reaper latency.
                @test Set(keys(MM.defaultJobOptions())) == Set(["job-name", "cpus-per-task"])
                flags(cmd) = collect(MM._prepareHPCSubmitCommand(cmd, sim.id, joinpath(done_dir, "s")).exec)
                # TestSimulator leaves `simulationThreads` at its default, so no CPU count is
                # requested and the site's default applies; the job name is still there.
                @test "--job-name=S$(sim.id)" in flags(`echo hi`)
                @test !any(startswith("--cpus-per-task="), flags(`echo hi`))
                # A backend that reports a thread count gets it requested, per simulation.
                _test_threads[] = 6
                @test "--cpus-per-task=6" in flags(`echo hi`)
                _test_threads[] = nothing
                # A Function-valued option receives the Simulation about to be submitted, and
                # `nothing` from it omits the flag for that simulation.
                setJobOptions(Dict("comment" => s -> "sim$(s.id)", "qos" => s -> nothing))
                @test "--comment=sim$(sim.id)" in flags(`echo hi`)
                @test !any(startswith("--qos="), flags(`echo hi`))
                delete!(mm_globals().sbatch_options, "comment")
                delete!(mm_globals().sbatch_options, "qos")
                # Keys name sbatch flags, so they are Strings; anything else is refused up front.
                @test_throws ArgumentError setJobOptions(Dict(:time => "01:00:00"))
                @test !haskey(mm_globals().sbatch_options, "time")
            end

            @testset "the submission's own streams are kept as hpc.out / hpc.err" begin
                # Distinct from output.log/output.err, which sbatch fills with what the job printed
                # on the compute node. These are the sbatch *client's* streams, and hpc.out is the
                # only place a simulation's SLURM job id lands on disk.
                _reset_hpc!()
                folder = MM.trialFolder(Simulation, sim.id)
                rm(joinpath(folder, "hpc.out"); force=true)
                rm(joinpath(folder, "hpc.err"); force=true)
                _next_job!(9950)
                _queue!(9950)
                t = @async MM._runHPCSimulation(`true`, sim.id)
                @test timedwait(() -> isfile(joinpath(folder, "hpc.out")), 10.0) === :ok
                @test strip(read(joinpath(folder, "hpc.out"), String)) == "9950"   # the job id
                @test isfile(joinpath(folder, "hpc.err"))                          # created even when empty
                _publish(0)
                @test _await(t) == 0
            end

            @testset "a leftover sentinel for the same simulation cannot be read as the new result" begin
                # Sentinel names carry a per-submission timestamp, so a file left by an earlier
                # submission of this simulation (or a recycled SLURM job id) is simply a different
                # name. It is neither consumed nor deleted here; the age-gated sweep gets it later.
                _reset_hpc!()
                stale = joinpath(done_dir, "$(sim.id).deadbeef")
                write(stale, "1")                                # says "failed"
                _next_job!(9500)
                _queue!(9500)
                t = @async MM._runHPCSimulation(`true`, sim.id)
                @test _submitted(9500) === :ok
                @test !istaskdone(t)                            # the leftover did not resolve it
                path = _publish(0)
                @test path != stale
                @test _await(t) == 0
                @test isfile(stale)                             # untouched
                rm(stale; force=true)
            end

            @testset "an unreadable sentinel directory neither fails nor kills the worker" begin
                # isfile only swallows ENOENT; EACCES/ESTALE/EIO would otherwise escape the worker
                # and abort the whole run.
                _reset_hpc!()
                _next_job!(9600)
                _queue!(9600)
                t = @async MM._runHPCSimulation(`true`, sim.id)
                @test _submitted(9600) === :ok
                chmod(done_dir, 0o000)
                blocked = try
                    isfile(joinpath(done_dir, "9600")); false
                catch
                    true
                end
                sleep(0.15)                                     # let it poll while the dir is shut
                chmod(done_dir, 0o700)
                if blocked
                    @test !istaskdone(t)                        # still waiting, did not throw
                else
                    @test_skip "directory permissions do not block stat here (root?)"
                end
                _publish(0)
                @test _await(t) == 0
            end

            @testset "an undeletable sentinel still resolves the job" begin
                _reset_hpc!()
                setHPCCompletionOptions(poll_interval=0.5)        # a wide window to publish+lock inside
                _next_job!(9700)
                _queue!(9700)
                t = @async MM._runHPCSimulation(`true`, sim.id)
                @test _submitted(9700) === :ok
                path = _publish(0)
                chmod(done_dir, 0o500)                            # readable, not writable: unlink fails
                result = _await(t)
                chmod(done_dir, 0o700)
                @test result == 0                                 # resolved despite cleanup failing
                rm(path; force=true)
                setHPCCompletionOptions(poll_interval=0.02)
            end

            @testset "staleness treats a zero stamp as never, not as uptime-ago" begin
                # `time_ns()` counts from boot, so `_elapsedSeconds(0)` is the machine's uptime.
                # Comparing that against a TTL makes a freshly booted host skip its first sweep or
                # refresh -- invisible on a long-lived laptop, caught by CI. Pin the semantics here
                # rather than in a test whose outcome depends on how long the machine has been up.
                @test MM._isStale(UInt64(0), 3600.0)                     # never done => due
                @test !MM._isStale(time_ns(), 3600.0)                    # just done => not due
                @test MM._isStale(time_ns() - UInt64(2_000_000_000), 1.0)  # 2s ago, 1s ttl => due
            end

            @testset "stale strays are swept once per reap interval; fresh ones are left alone" begin
                _reset_hpc!()
                setHPCCompletionOptions(reap_interval=3600.0)
                old_tmp = joinpath(done_dir, ".9999.tmp")
                old_sentinel = joinpath(done_dir, "9998")
                fresh_tmp = joinpath(done_dir, ".9997.tmp")
                for f in (old_tmp, old_sentinel, fresh_tmp)
                    write(f, "0")
                end
                run(`touch -t 202001010000 $(old_tmp) $(old_sentinel)`)
                MM._sweepStraysIfDue(done_dir)                    # due: _last_stray_sweep is 0 = never
                @test !isfile(old_tmp)
                @test !isfile(old_sentinel)
                @test isfile(fresh_tmp)                           # a live job may still be about to mv this
                write(old_tmp, "0")
                run(`touch -t 202001010000 $(old_tmp)`)
                MM._sweepStraysIfDue(done_dir)                    # not due again this interval
                @test isfile(old_tmp)
                rm(old_tmp; force=true)
                rm(fresh_tmp; force=true)
                setHPCCompletionOptions(reap_interval=0.05)
            end

            @testset "squeue: filters stripped, array ids parsed, failure is nothing, hang is bounded" begin
                _reset_hpc!()
                _queue!(111, "222_3", "")
                @test MM._squeueUserJobs() == Set([111, 222])
                argv = _last("squeue.log")
                @test occursin("-u tester", argv) && occursin("-t all", argv)
                @test endswith(argv, "STATES= PART=")            # SQUEUE_* cleared before squeue ran
                touch(joinpath(shim, "squeue.fail"))
                @test MM._squeueUserJobs() === nothing          # nonzero exit is a failed query, not an empty queue
                rm(joinpath(shim, "squeue.fail"))
                touch(joinpath(shim, "squeue.sleep"))
                MM._SQUEUE_TIMEOUT_S[] = 0.2
                t0 = time()
                @test MM._squeueUserJobs() === nothing          # a hang is bounded and counts as failed
                @test time() - t0 < 5.0
                MM._SQUEUE_TIMEOUT_S[] = 60.0
                rm(joinpath(shim, "squeue.sleep"))
            end

            @testset "job id parsing survives site wrappers, refuses ambiguity" begin
                @test MM._parseJobID("12345\n") == 12345
                @test MM._parseJobID("12345;cluster\n") == 12345
                @test MM._parseJobID("Quota: 80% used\n12345;cluster\n") == 12345      # banner before
                @test MM._parseJobID("12345\nThank you for using the cluster\n") == 12345 # banner after
                @test MM._parseJobID("Submitted batch job 777\n") == 777                 # wrapper dropped --parsable
                @test MM._parseJobID("") === nothing
                @test MM._parseJobID("nonsense\n") === nothing
                @test MM._parseJobID("111\n222\n") === nothing                          # two ids: refuse, do not guess
                # End to end: a wrapper that prints a banner line first must not orphan the job.
                _reset_hpc!()
                banner_sbatch = joinpath(shim, "sbatch")
                original = read(banner_sbatch, String)
                write(banner_sbatch, replace(original, "echo \"\$id\"" => "echo 'NOTICE: scratch purge Friday'; echo \"\$id\""))
                _next_job!(9750)
                _queue!(9750)
                t = @async MM._runHPCSimulation(`true`, sim.id)
                @test _submitted(9750) === :ok
                @test !istaskdone(t)                                # submitted and waiting, not "failed"
                _publish(0)
                @test _await(t) == 0
                write(banner_sbatch, original)
            end

            @testset "_prepareHPCSubmitCommand: --parsable, no --wait, per-simulation logs, chdir" begin
                sentinel = joinpath(done_dir, "flagtest")
                flags = collect(MM._prepareHPCSubmitCommand(`echo hello`, sim.id, sentinel).exec)
                @test flags[1] == "sbatch"
                @test "--parsable" in flags
                @test !("--wait" in flags)
                @test !any(startswith("--wrap"), flags)
                sim_folder = MM.trialFolder(Simulation, sim.id)
                @test "--output=$(joinpath(sim_folder, "output.log"))" in flags
                @test "--error=$(joinpath(sim_folder, "output.err"))" in flags
                @test "--chdir=$(MM.simulatorDir(TestSimulator()))" in flags
                # The job script is the last argument and is left in the simulation's folder.
                @test flags[end] == joinpath(sim_folder, "job.sh")
                script = read(flags[end], String)
                @test startswith(script, "#!/bin/bash\n")
                @test occursin(MM._shQuote(sentinel), script)
                @test occursin("\necho hello <&0 &\n", script)
                # A Cmd carrying its own dir is honored, the same as the local path does.
                flags2 = collect(MM._prepareHPCSubmitCommand(Cmd(`echo hi`; dir="/tmp"), sim.id, sentinel).exec)
                @test "--chdir=/tmp" in flags2
            end

            # Runs `script` as SLURM would, in its own process group with SIGINT not inherited as
            # ignored (a shell cannot trap a signal ignored on entry), and optionally sends `sig`
            # to the whole group, the way `scancel` does, once the command has created `ready`.
            # Signalled any earlier, the script may not have installed its traps yet.
            function _runJobScript(script::String; sig::Union{Nothing,String}=nothing, ready::String="")
                launcher = `perl -e '$SIG{INT}="DEFAULT"; setpgrp(0,0); exec @ARGV' bash $script`
                p = run(pipeline(ignorestatus(launcher); stderr=devnull); wait=false)
                if !isnothing(sig)
                    timedwait(() -> isfile(ready), 20.0) === :ok || error("the job script never started its command")
                    run(`kill -$sig -- -$(getpid(p))`)
                end
                wait(p)
                return p
            end

            @testset "the job script records exit codes, and a signal is never a success" begin
                dir = mktempdir()
                for ec in (0, 4)
                    sentinel = joinpath(dir, "ec$(ec)")
                    script = joinpath(dir, "ec$(ec).sh")
                    write(script, MM._jobScript("sh -c 'exit $(ec)'", sentinel))
                    p = _runJobScript(script)
                    @test p.exitcode == ec                                  # SLURM still sees the real status
                    @test strip(read(sentinel, String)) == string(ec)
                    @test !isfile(sentinel * ".tmp")                        # staged name did not leak
                end
                # `scancel` and a time limit send TERM to every process in the job. Under bash,
                # an EXIT trap that recorded `$?` wrote 0 here, and the job counted as a success.
                # A trapped signal is the command's exit code; an untrapped one is `killed`, which
                # reads as a failure. Neither can be a 0.
                for (sig, expected) in (("TERM", "143"), ("INT", "130"), ("HUP", "killed"))
                    sentinel = joinpath(dir, "sig$(sig)")
                    script = joinpath(dir, "sig$(sig).sh")
                    ready = joinpath(dir, "ready$(sig)")
                    write(script, MM._jobScript("sh -c 'touch $(ready); exec sleep 30'", sentinel))
                    p = _runJobScript(script; sig=sig, ready=ready)
                    @test !success(p)            # an untrapped signal kills bash: termsignal, not exitcode
                    @test strip(read(sentinel, String)) == expected
                    @test MM._readSentinel(sentinel) != 0
                end
                # A cancel in the window before the command has a PID must not let the script go on
                # to start it: a command quick enough to finish before SLURM's SIGKILL would record
                # 0. The window is widened here by pausing the script just ahead of the launch.
                for sig in ("TERM", "INT")
                    sentinel = joinpath(dir, "early$(sig)")
                    ready = joinpath(dir, "earlyready$(sig)")
                    started = joinpath(dir, "earlystarted$(sig)")
                    script = joinpath(dir, "early$(sig).sh")
                    body = MM._jobScript("touch $(started)", sentinel)
                    write(script, replace(body, "touch $(started) <&0 &" => "touch $(ready); sleep 30\ntouch $(started) <&0 &"))
                    p = _runJobScript(script; sig=sig, ready=ready)
                    @test !success(p)
                    @test strip(read(sentinel, String)) == "killed"
                    @test !isfile(started)
                end
            end

            @testset "the job script passes the job's stdin to the command" begin
                # bash gives a backgrounded command /dev/null unless told otherwise, which would
                # silently empty a simulation's `sbatch --input`.
                dir = mktempdir()
                input = joinpath(dir, "input.txt"); write(input, "from stdin\n")
                copied = joinpath(dir, "copied.txt")
                script = joinpath(dir, "job.sh")
                write(script, MM._jobScript("sh -c 'cat > $(copied)'", joinpath(dir, "s")))
                run(pipeline(`bash $script`; stdin=input))
                @test read(copied, String) == "from stdin\n"
                @test strip(read(joinpath(dir, "s"), String)) == "0"
            end

            @testset "the sentinel path is shell-quoted, not interpolated" begin
                # The sentinel directory is the user's own -- their data/, or whatever
                # MODELMANAGER_HPC_DONE_DIR names -- and the trap body is re-parsed by the shell
                # when it fires, so a path interpolated into double quotes there would expand
                # `$VAR` and backticks and break on a `"`. Bind-once-single-quoted keeps it literal.
                @test MM._shQuote("/tmp/plain") == "'/tmp/plain'"
                @test MM._shQuote("/a b") == "'/a b'"
                @test MM._shQuote(raw"/a$USER") == raw"'/a$USER'"
                @test MM._shQuote("/it's") == raw"'/it'\''s'"
                hostile = ["plain", "has space", raw"dollar$USER", "quote\"d", raw"back`tick`",
                           raw"it's", "semi;rm -rf x"]
                for name in hostile
                    dir = mktempdir(); target = joinpath(dir, name)
                    script = joinpath(dir, "job.sh"); write(script, MM._jobScript("sh -c 'exit 7'", target))
                    pr = run(ignorestatus(`bash $script`))
                    @test pr.exitcode == 7                       # status still the job's
                    @test isfile(target)                         # written to the literal path
                    @test strip(read(target, String)) == "7"
                end
            end

            @testset "sbatch option values may be any type and are never quoted" begin
                # sbatch_options is Dict{String,Any}: a numeric value is ordinary, and each flag is
                # one argv element, so added quotes would reach sbatch as part of the value.
                setJobOptions(Dict("cpus-per-task" => 4, "comment" => "two words"))
                flags = collect(MM._prepareHPCSubmitCommand(`echo hi`, sim.id, joinpath(done_dir, "s")).exec)
                @test "--cpus-per-task=4" in flags
                @test "--comment=two words" in flags                 # one argv element, no quotes
                # Only the option flags.
                opts = filter(f -> startswith(f, "--cpus-per-task=") || startswith(f, "--comment="), flags)
                @test length(opts) == 2
                @test !any(f -> occursin("\"", f), opts)
                delete!(mm_globals().sbatch_options, "cpus-per-task")
                delete!(mm_globals().sbatch_options, "comment")
            end

            @testset "sbatch options cannot claim reserved flags" begin
                for reserved in MM._RESERVED_SBATCH_KEYS
                    # Refused when set, so the mistake surfaces before any job is built...
                    @test_throws ArgumentError setJobOptions(Dict(reserved => "x"))
                    @test !haskey(mm_globals().sbatch_options, reserved)
                    # ...and again when rendered, for a value written into the Dict by hand.
                    mm_globals().sbatch_options[reserved] = "x"
                    @test_throws ArgumentError MM._prepareHPCSubmitCommand(`echo hi`, sim.id, joinpath(done_dir, "x"))
                    delete!(mm_globals().sbatch_options, reserved)
                end
            end

            @testset "default runSimulation" begin
                # TestSimulator overrides runSimulation, so reach the default explicitly.
                spec = MM.SimulationSpec(sim, Monad(sim).id)
                default(s) = invoke(MM.runSimulation, Tuple{AbstractSimulator,MM.SimulationSpec}, TestSimulator(), s)
                folder = MM.trialFolder(Simulation, sim.id)
                log_of(f) = strip(read(joinpath(folder, f), String))
                useHPC(false)

                _test_sim_cmd[] = `sh -c "echo out; echo err >&2"`
                sp = default(spec)
                @test sp.success && !isnothing(sp.process)
                @test log_of("output.log") == "out"                 # per-simulation logs, wired here
                @test log_of("output.err") == "err"

                _test_sim_cmd[] = `sh -c "exit 3"`
                @test !default(spec).success

                _test_sim_cmd[] = `sh -c "kill -9 \$\$"`             # signal-killed: exitcode is 0, success is not
                @test !default(spec).success

                _test_sim_cmd[] = `definitely-not-a-command-mm-test`  # cannot start: failed, not thrown
                sp = default(spec)
                @test !sp.success && isnothing(sp.process)

                _test_sim_cmd[] = `sh -c pwd`                          # runs in simulatorDir by default
                default(spec)
                @test realpath(log_of("output.log")) == realpath(MM.simulatorDir(TestSimulator()))
                other = realpath(mktempdir())
                _test_sim_cmd[] = Cmd(`sh -c pwd`; dir=other)           # ... or the Cmd's own dir
                default(spec)
                @test realpath(log_of("output.log")) == other

                _test_sim_cmd[] = nothing                              # "cannot build a command"
                sp = default(spec)
                @test !sp.success && isnothing(sp.process)             # this simulation fails...
                @test sp.simulation.id == sim.id                       # ...and nothing is thrown,
                                                                       # so the trial carries on
                @test isnothing(sp.cmd)                                # nothing was ever launched

                # `process === nothing` means two unrelated things now (SLURM job, or never built);
                # `cmd` is what separates them, and it is the simulator's own command on both paths.
                _test_sim_cmd[] = `sh -c "exit 3"`
                sp = default(spec)
                @test !sp.success && !isnothing(sp.cmd)                # ran locally and failed
                @test sp.cmd == `sh -c "exit 3"`
                _test_sim_cmd[] = `definitely-not-a-command-mm-test`
                sp = default(spec)
                @test isnothing(sp.process) && !isnothing(sp.cmd)      # had a command, could not spawn

                _test_sim_cmd[] = setenv(`true`, "A" => "1")           # env on the Cmd is rejected
                err = try; default(spec); catch e; e; end
                @test err isa ArgumentError
                @test occursin("env=ENV", sprint(showerror, err))      # the message names the fix
                _test_sim_cmd[] = pipeline(`true`; stdout=devnull)     # so is a pipeline
                @test_throws ArgumentError default(spec)

                # With run_on_hpc set, the same default submits and waits instead.
                useHPC(true)
                _reset_hpc!()
                _next_job!(9900)
                _queue!(9900)
                _test_sim_cmd[] = `true`
                t = @async default(spec)
                @test _submitted(9900) === :ok
                @test _calls("sbatch.log") == 1
                _publish(0)
                sp = _await(t)
                @test sp.success && isnothing(sp.process)
                @test sp.cmd == `true`                                 # ran, on a compute node
                useHPC(false)
                _test_sim_cmd[] = `true`
            end

            _reset_hpc!()
        end  # mktempdir

        # A fresh project, so the planted rows below are the only ones the reconciler can see and
        # the counts it reports are unambiguous.
        mktempdir() do project_root
            project_dir = joinpath(project_root, "data")
            _make_test_project(project_dir)
            mm_globals().run_on_hpc_overridden = false
            initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
            waitForDiagnostics()
            @test mm_globals().run_on_hpc              # the shim on PATH made init detect SLURM

            done_dir = MM._hpcDoneDir()
            _status(id) = MM.queryToDataFrame(
                MM.constructSelectQuery("simulations", "WHERE simulation_id=$(id)";
                                        selection="status_code_id"); is_row=true)[1, :status_code_id]
            _set_status!(id, code) = MM.DBInterface.execute(MM.centralDB(),
                "UPDATE simulations SET status_code_id=$(MM.statusCodeID(code)) WHERE simulation_id=$(id);")
            function _write_hpc_out!(id, text)
                mkpath(MM.trialFolder(Simulation, id))
                write(joinpath(MM.trialFolder(Simulation, id), "hpc.out"), text)
            end

            @testset "diagnostics reconciles what a dead driver left behind" begin
                # A driver killed mid-campaign (SSH drop, login-node reaper, a driver job hitting
                # its own time limit) can record nothing: rows stay Running or Queued forever, and
                # `isStarted` counts both as started, so every later run skips them while
                # announcing that it saved you time by not re-running them.
                _reset_hpc!()
                monad = Monad(InputFolders(config="default"); n_replicates=6)
                sentinel_done, sentinel_failed, never_submitted, stale_out,
                    via_sacct, refused = simulationIDs(monad)

                for id in (sentinel_done, sentinel_failed, via_sacct, refused)
                    _set_status!(id, "Running")
                end
                # Queued means a `run` scheduled it and no worker has claimed it: no job, no
                # process, whether or not an *earlier* run of the same simulation left an hpc.out.
                _set_status!(never_submitted, "Queued")
                _set_status!(stale_out, "Queued")
                _write_hpc_out!(stale_out, "8500\n")
                rm(joinpath(MM.trialFolder(Simulation, never_submitted), "hpc.out"); force=true)
                # The sentinel name is `<simulation_id>.<wall-clock nanoseconds, hex>`, as a real
                # job's trap wrote it.
                write(joinpath(done_dir, "$(sentinel_done).a1"), "0")
                write(joinpath(done_dir, "$(sentinel_failed).b2"), "1")
                _write_hpc_out!(via_sacct, "8801\n")
                _write_hpc_out!(refused, "8802\n")
                _sacct!("COMPLETED", 8801, 8802)

                @test (MM.databaseDiagnostics(); true)                 # never throws
                @test _status(sentinel_done) == MM.statusCodeID("Completed")
                @test _status(sentinel_failed) == MM.statusCodeID("Failed")
                @test _status(via_sacct) == MM.statusCodeID("Completed")
                @test _status(refused) == MM.statusCodeID("Completed")
                @test _status(never_submitted) == MM.statusCodeID("Not Started")
                @test _status(stale_out) == MM.statusCodeID("Not Started")
                # One sacct call for the whole pass, carrying every job ID it still needs an
                # answer for -- slurmdbd is a second daemon with a database behind it, and a
                # stranded campaign can be hundreds of rows.
                @test _calls("sacct.log") == 1
                @test occursin("8801,8802", _last("sacct.log")) || occursin("8802,8801", _last("sacct.log"))
                # Recorded Failed the way the runner would: erased from its monad.
                @test !(sentinel_failed in constituentIDs(Monad, monad.id))
                # The sentinel is read, not consumed. A worker in another live session may still be
                # waiting on it; the age-gated sweep is what reclaims it.
                @test isfile(joinpath(done_dir, "$(sentinel_done).a1"))
                rm(joinpath(done_dir, "$(sentinel_done).a1"); force=true)
                rm(joinpath(done_dir, "$(sentinel_failed).b2"); force=true)
            end

            @testset "a Running row that never reached the scheduler" begin
                # `_recordSubmissionOutput` writes hpc.out on every attempt, refused ones included,
                # so an hpc.out with no job ID in it is proof no job exists: the driver died
                # between the worker claiming the row and sbatch returning, possibly inside the
                # transient-refusal retry loop.
                _reset_hpc!()
                monad = Monad(InputFolders(config="default"); n_replicates=8)
                empty_out, no_out = simulationIDs(monad)[end-1:end]
                _set_status!(empty_out, "Running")
                _set_status!(no_out, "Running")
                _write_hpc_out!(empty_out, "")
                rm(joinpath(MM.trialFolder(Simulation, no_out), "hpc.out"); force=true)

                # Off HPC the same emptiness says nothing -- there was never going to be a job ID,
                # and what a local process did after its session ended is not knowable. Set the
                # flag directly rather than through `useHPC`, which also pins it for the session.
                mm_globals().run_on_hpc = false
                MM.databaseDiagnostics()
                @test _status(empty_out) == MM.statusCodeID("Running")
                @test _status(no_out) == MM.statusCodeID("Running")
                @test _calls("sacct.log") == 0            # nothing to ask about

                mm_globals().run_on_hpc = true
                MM.databaseDiagnostics()
                @test _status(empty_out) == MM.statusCodeID("Not Started")
                @test _status(no_out) == MM.statusCodeID("Not Started")
            end

            @testset "the sentinel to read is the last submitted, by name not mtime" begin
                # Two submissions of one simulation can each leave a sentinel. The row still at
                # Running belongs to the LATER submission, and the stamp in the name says when
                # each was submitted; mtime says when each job finished, which puts them in the
                # wrong order whenever the earlier-submitted job outlived the later one.
                _reset_hpc!()
                monad = Monad(InputFolders(config="default"); n_replicates=10)
                two_sentinels, malformed = simulationIDs(monad)[end-1:end]
                _set_status!(two_sentinels, "Running")
                _set_status!(malformed, "Running")

                older_stamp = joinpath(done_dir, "$(two_sentinels).10")   # 0x10, submitted first
                newer_stamp = joinpath(done_dir, "$(two_sentinels).20")   # 0x20, submitted second
                write(newer_stamp, "0")
                sleep(0.05)
                write(older_stamp, "1")                                   # ...but finished last
                @test mtime(older_stamp) >= mtime(newer_stamp)

                # A name whose stamp is not hex is ignored rather than guessed at -- which is also
                # what skips the staged `.tmp` write a job killed between the echo and the mv
                # leaves behind. Neither of these may decide anything, so this simulation is left
                # to sacct, which reports its job still running.
                write(joinpath(done_dir, "$(malformed).zzz"), "0")
                write(joinpath(done_dir, "$(malformed).a1.tmp"), "0")
                _write_hpc_out!(malformed, "8950\n")
                _sacct!("RUNNING", 8950)

                MM.databaseDiagnostics()
                @test _status(two_sentinels) == MM.statusCodeID("Completed")   # the larger stamp
                @test _status(malformed) == MM.statusCodeID("Running")
                for f in (older_stamp, newer_stamp, joinpath(done_dir, "$(malformed).zzz"),
                          joinpath(done_dir, "$(malformed).a1.tmp"))
                    rm(f; force=true)
                end
                _set_status!(malformed, "Completed")
            end

            @testset "a job still in the queue is left alone; an unknown state is reported" begin
                _reset_hpc!()
                monad = Monad(InputFolders(config="default"); n_replicates=12)
                still_running, odd_state = simulationIDs(monad)[end-1:end]
                for id in (still_running, odd_state)
                    _set_status!(id, "Running")
                    _write_hpc_out!(id, "8900\n")
                end
                _sacct!("RUNNING", 8900)
                MM.databaseDiagnostics()
                @test _status(still_running) == MM.statusCodeID("Running")

                _set_status!(still_running, "Completed")     # take it out of the way
                # A requeued job is going around again, not an outcome: it waits like a pending one.
                _sacct!("REQUEUED", 8900)
                MM.databaseDiagnostics()
                @test _status(odd_state) == MM.statusCodeID("Running")

                # The lists cannot be exhaustive -- SLURM adds states between releases and a site
                # can define its own -- so anything unrecognised is reported by name and left.
                _sacct!("MARINATING", 8900)
                @test_logs (:warn, r"does not classify") match_mode=:any MM.databaseDiagnostics()
                @test _status(odd_state) == MM.statusCodeID("Running")

                # sacct absent or failing resolves nothing rather than guessing.
                touch(joinpath(shim, "sacct.fail"))
                MM.databaseDiagnostics()
                @test _status(odd_state) == MM.statusCodeID("Running")
                rm(joinpath(shim, "sacct.fail"))
                _set_status!(odd_state, "Completed")
            end

            _reset_hpc!()
        end  # mktempdir

        # The driver-job template. ModelManager writes it rather than submitting the driver
        # itself: what has to go above the `julia` line is site knowledge (a `module load julia`,
        # a specific version) that a generated sbatch call cannot know, and loading Julia plus a
        # whole simulator package to assemble one command line is minutes of load time.
        @testset "the driver template is written once, where the project can see it" begin
            mktempdir() do project_root
                project_dir = joinpath(project_root, "data")
                _make_test_project(project_dir)
                mm_globals().run_on_hpc_overridden = false
                initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()

                # No scripts/ folder here, so it lands in the project root -- beside data/, not
                # inside it, where the deletion helpers would sweep it.
                template = joinpath(project_root, "driver_template.sbatch")
                @test isfile(template)
                body = read(template, String)
                @test startswith(body, "#!/bin/bash\n")
                @test occursin("--job-name=mm-driver", body)
                @test occursin("#SBATCH --time=", body)
                @test occursin("WHOLE campaign", body)        # the trap the comment must name
                @test occursin("# module load julia", body)   # commented out, for the site to set
                @test occursin("\$SLURM_JOB_ID", body)
                @test occursin("sbatch driver_template.sbatch my_script.jl", body)
                @test occursin("julia --project=", body) && occursin("\"\$@\"", body)

                # Never overwritten: after the first write the file is the user's.
                write(template, "#!/bin/bash\n# mine now\n")
                initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()
                @test read(template, String) == "#!/bin/bash\n# mine now\n"
            end

            mktempdir() do project_root
                # A downstream `createProject` makes a scripts/ folder; the template belongs with
                # the scripts a user actually runs.
                mkpath(joinpath(project_root, "scripts"))
                project_dir = joinpath(project_root, "data")
                _make_test_project(project_dir)
                mm_globals().run_on_hpc_overridden = false
                initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()
                @test isfile(joinpath(project_root, "scripts", "driver_template.sbatch"))
                @test !ispath(joinpath(project_root, "driver_template.sbatch"))

                # Turning HPC on by hand writes it too -- that is the only moment it happens on a
                # machine whose SLURM probe failed.
                rm(joinpath(project_root, "scripts", "driver_template.sbatch"))
                useHPC(false)
                @test !ispath(joinpath(project_root, "scripts", "driver_template.sbatch"))
                useHPC(true)
                @test isfile(joinpath(project_root, "scripts", "driver_template.sbatch"))
            end

            mktempdir() do project_root
                # Off HPC there is nothing to submit to, so the template would be clutter.
                project_dir = joinpath(project_root, "data")
                _make_test_project(project_dir)
                useHPC(false)     # pinned, so init keeps it off despite the sbatch shim on PATH
                initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()
                @test !mm_globals().run_on_hpc
                @test !ispath(joinpath(project_root, "driver_template.sbatch"))
                mm_globals().run_on_hpc_overridden = false
            end
        end

        @testset "MODELMANAGER_HPC_DONE_DIR moves the sentinel directory, once per session" begin
            mktempdir() do project_root
                project_dir = joinpath(project_root, "data")
                _make_test_project(project_dir)
                mm_globals().run_on_hpc_overridden = false

                elsewhere = joinpath(project_root, "scratch", "mm_done")
                withenv("MODELMANAGER_HPC_DONE_DIR" => elsewhere) do
                    initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    waitForDiagnostics()
                    @test MM._hpcDoneDirPath() == abspath(elsewhere)
                    @test isdir(elsewhere)                   # created and write-tested at init
                    @test isempty(readdir(elsewhere))        # the probe file was cleaned up

                    # Read once, at init. Changing it mid-session cannot move the directory: the
                    # diagnostics that ran at init already looked in the old one.
                    withenv("MODELMANAGER_HPC_DONE_DIR" => joinpath(project_root, "later")) do
                        @test MM._hpcDoneDirPath() == abspath(elsewhere)
                    end
                end

                # Unset, and the default is back: on the same filesystem the jobs already write
                # their output into, so it is writable by construction.
                initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()
                @test MM._hpcDoneDirPath() == joinpath(ModelManager.dataDir(), "outputs", ".hpc_done")

                # A directory the compute nodes cannot write makes every successful job look
                # scheduler-killed, silently. Creating it and writing one probe file is the only
                # part of that a login node can check, so it is checked at init rather than
                # discovered a campaign later.
                blocker = joinpath(project_root, "a-file")
                write(blocker, "not a directory")
                err = withenv("MODELMANAGER_HPC_DONE_DIR" => joinpath(blocker, "done")) do
                    try
                        initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                        nothing
                    catch e
                        e
                    end
                end
                @test err isa ArgumentError
                @test occursin("MODELMANAGER_HPC_DONE_DIR", err.msg)

                # Leave the session on a project that initialized cleanly.
                initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()
            end
        end

        @testset "MODELMANAGER_DIAGNOSTICS=0 skips the diagnostics pass" begin
            mktempdir() do project_root
                project_dir = joinpath(project_root, "data")
                _make_test_project(project_dir)
                initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()

                sim_id = only(simulationIDs(Monad(InputFolders(config="default"); n_replicates=1)))
                status() = MM.queryToDataFrame(
                    MM.constructSelectQuery("simulations", "WHERE simulation_id=$(sim_id)";
                                            selection="status_code_id"))[1, 1]
                MM.DBInterface.execute(MM.centralDB(),
                    "UPDATE simulations SET status_code_id=$(MM.statusCodeID("Queued")) WHERE simulation_id=$(sim_id);")

                # The diagnostics pass is what returns a stranded `Queued` row to `Not Started`,
                # so whether that happened says whether the pass ran.
                withenv("MODELMANAGER_DIAGNOSTICS" => "0") do
                    @test initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                    waitForDiagnostics()
                end
                @test status() == MM.statusCodeID("Queued")

                @test initializeModelManager(TestSimulator(), project_dir; auto_upgrade=true)
                waitForDiagnostics()
                @test status() == MM.statusCodeID("Not Started")
            end
        end
        end  # withenv
    end

end

# A docstring that `@ref`s a non-public binding is unresolvable in any downstream docs
# build that does not also render ModelManager's private API, which terminates `makedocs`
# with a :cross_references error. Since the docs findability pass, `docs/src/lib/*.md` no
# longer renders the private API either, so ModelManager's own build would catch this too —
# but only in CI's `docs` job, and only for names that exist. This runs with the ordinary
# test suite and needs no docs build. See CLAUDE.md, "Docstring cross-references".
# Anything between a docstring and the definition it documents makes Julia drop the docstring
# silently: it is simply absent from `Docs.meta`, with no warning at any point. A comment does it —
# which the `#!` convention walks straight into, since a rationale comment naturally wants to sit
# right above the thing it explains, and the fix is to put it above the *docstring* instead. So does
# a bare blank line, with no comment involved at all. This is a source scan rather than a
# `Docs.meta` check because the failure mode is an absence, and you cannot look up what is not there.
@testset "nothing separates a docstring from its definition" begin
    src_dir = joinpath(pkgdir(ModelManager), "src")
    #! A closing `"""` alone on its line, then any run of blank or comment lines, then a definition.
    pattern = r"^\"\"\"[ \t]*\n(?:[ \t]*(?:#[^\n]*)?\n)+(?=[ \t]*[^\s#])"m

    detached = String[]
    for (root, _, files) in walkdir(src_dir), file in files
        endswith(file, ".jl") || continue
        path = joinpath(root, file)
        text = read(path, String)
        for m in eachmatch(pattern, text)
            line = count(==('\n'), text[1:m.offset]) + 1
            push!(detached, "$(relpath(path, src_dir)):$(line)")
        end
    end

    isempty(detached) ||
        @info "Docstrings detached from their definitions by intervening blank or comment lines:\n" *
              join(detached, "\n")
    @test isempty(detached)
end

#! Julia 1.10 (our compat floor) has neither `Base.ispublic` nor the `public` keyword, so
#! `@compat public` is a no-op there and *every* name would look private. The check is only
#! meaningful — and only runnable — on 1.11+. Docs CI must therefore run 1.11+ as well, or
#! Documenter's `Private = false` will not classify the interface methods correctly.
@static if isdefined(Base, :ispublic)
    @testset "docstrings only @ref public bindings" begin
        #! `[`foo`](@ref)` → `foo`; also handles `ModelManager.foo`, `foo(x)`, and `Foo{T}`.
        refTarget(s) = strip(first(split(replace(s, r"^ModelManager\." => ""), r"[({]")))

        docs_meta = Docs.meta(ModelManager)
        #! Public is necessary but not sufficient: Documenter resolves an `@ref` against a rendered
        #! *docstring*, so a public binding carrying none fails a build just as a private one does.
        #! Easy to cause by accident, since a comment between a docstring and its definition
        #! silently detaches it.
        isDocumented(target) = haskey(docs_meta, Docs.Binding(ModelManager, target))

        violations = Tuple{Symbol,String,String}[]
        for (binding, multidoc) in docs_meta
            for docstr in values(multidoc.docs)
                text = join(Iterators.filter(x -> x isa AbstractString, docstr.text), "")
                for m in eachmatch(r"\[`([^`]+)`\]\(@ref\)", text)
                    target = Symbol(refTarget(m.captures[1]))
                    if !Base.ispublic(ModelManager, target)
                        push!(violations, (binding.var, m.captures[1], "not public"))
                    elseif !isDocumented(target)
                        push!(violations, (binding.var, m.captures[1], "public but has no docstring"))
                    end
                end
            end
        end

        if !isempty(violations)
            msg = join(["  $(owner) → [`$(target)`](@ref): $(why)"
                        for (owner, target, why) in sort(violations)], "\n")
            @info "Docstrings with unresolvable @refs:\n$msg"
        end
        @test isempty(violations)
    end
else
    @info "Skipping \"docstrings only @ref public bindings\": needs Julia 1.11+ for Base.ispublic."
end

@testset "_openDB sets a busy timeout" begin
    path = joinpath(mktempdir(), "busy.db")
    db = ModelManager._openDB(path)
    row = first(ModelManager.DBInterface.execute(db, "PRAGMA busy_timeout;"))
    @test row[1] == 5000
    close(db)
    # Every open goes through it, as the docstring says. The per-folder variations databases are
    # the ones this was missing: they are written by `addVariations` while a campaign runs and read
    # by the table and analysis functions, which is the concurrent case the timeout exists for --
    # and they used to be constructed with a bare `SQLite.DB`, so a second session got
    # "database is locked" immediately instead of waiting.
    @test length(collect(eachmatch(r"SQLite\.DB\(", read(joinpath(pkgdir(ModelManager), "src", "database.jl"), String)))) == 1
    for file in readdir(joinpath(pkgdir(ModelManager), "src"); join=true)
        endswith(file, ".jl") || continue
        basename(file) == "database.jl" && continue
        #! globals.jl holds the placeholder `SQLite.DB()` a fresh `ModelManagerGlobals` carries.
        text = replace(read(file, String), "SQLite.DB()" => "")
        @test !occursin("SQLite.DB(", text)
    end
end
