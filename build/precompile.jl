# Precompile trace for create_library: exercise the real C entry point on a
# CSV covering every column type the exporter handles, so CSV parsing,
# cleaning and Arrow export are all compiled into libkaoscleaner.
using KaosCleaner
using KaosCleaner: ArrowSchema, ArrowArray, ArrowArrayStream

# Helper for safe Cstring conversion and GC preservation
with_cstr(f, s::AbstractString) = (c = Base.cconvert(Cstring, s); GC.@preserve c f(Base.unsafe_convert(Cstring, c)))

# Helper to manage ArrowSchema + ArrowArray lifecycle safely
function with_arrow_pair(f; release_on_exit::Bool = true)
    schema = Libc.calloc(1, sizeof(ArrowSchema))
    array  = Libc.calloc(1, sizeof(ArrowArray))
    try
        return f(schema, array)
    finally
        if release_on_exit
            unsafe_load(Ptr{ArrowArray}(array)).release == C_NULL || KaosCleaner.release!(schema, array)
        end
        Libc.free(schema)
        Libc.free(array)
    end
end

function check_rc(rc::Integer, ctx::AbstractString = "")
    rc == 0 || error("precompile trace failed ($ctx): ", unsafe_string(KaosCleaner.kaos_last_error()))
end

mktempdir() do tmpdir
    # 1. Core types + duplicate row
    path = joinpath(tmpdir, "trace.csv")
    write(path, """
    Int Col,Float Col,Bool Col,Date Col,DateTime Col,Text Col,Empty Col
    1,1.5,true,2024-01-01,2024-01-01T10:00:00,a,
    2,NA,false,2024-01-02,2024-01-02T11:30:00, b ,NA
    ,3.5,,,,NA,
    2,NA,false,2024-01-02,2024-01-02T11:30:00, b ,NA
    """)

    # 2. Multi-threaded parsing path (> PARALLEL_MIN_ROWS)
    big = joinpath(tmpdir, "trace_big.csv")
    open(big, "w") do io
        println(io, "ID,Reading, Place ,When,Label")
        for i in 1:60_000
            println(io, i, ",", isodd(i) ? "NA" : string(i / 7), ",", (" loc_1", "loc_2 ", "N/A")[i % 3 + 1],
                    ",2024-01-0", i % 9 + 1, "T10:30:00,label_", i % 997)
        end
    end

    csvs = [path, big]
    sample = joinpath(@__DIR__, "..", "julia", "KaosCleaner.jl", "test", "test_set.csv")
    isfile(sample) && push!(csvs, sample)

    for csv in csvs
        with_arrow_pair() do schema, array
            rc = with_cstr(c_csv -> KaosCleaner.process_dataset(c_csv, schema, array), csv)
            check_rc(rc, "process_dataset: $csv")
        end
    end

    # 3. Options, type inference, imputation, and log collection
    messy = joinpath(tmpdir, "trace_messy.csv")
    write(messy, """
    Paid,Amount,Day,Score,City
    Yes,"\$1,200.50",13/01/2024,1.5,A
    no,€3,02/02/2024,,
    Y,40,28/02/2024,3,A
    """)

    messy_opts = (
        """{"drop": ["City"], "impute": {"score": "median"}, "missing_values": ["-"], "datetime_formats": ["dd/mm/yyyy"]}""",
        """{"impute": "ffill"}""",
        """{"impute": "mean"}""",
        """{"impute": "mode"}""",
        """{"source_row": true}""",
        """{"raw": true, "source_row": true}"""
    )
    for opts in messy_opts
        with_arrow_pair() do schema, array
            rc = with_cstr(messy) do c_messy
                with_cstr(c_opts -> KaosCleaner.process_dataset_with_options(c_messy, c_opts, schema, array), opts)
            end
            check_rc(rc, "messy opts: $opts")
        end
    end
    unsafe_string(KaosCleaner.kaos_take_logs())

    # 4. EU delimiter, decimal comma, comment, and header offset
    eu = joinpath(tmpdir, "trace_eu.txt")
    write(eu, "Report 2024\n# exported\nName;Amount;Day\nA;1.234,50;2024-01-02\nB;7,25;2024-01-03\n")
    for opts in ("""{"delimiter": ";", "decimal": ",", "thousands": ".", "comment": "#", "header": 2}""",
                 """{"delimiter": "\\t", "header": 0}""")
        with_arrow_pair() do schema, array
            rc = with_cstr(eu) do c_eu
                with_cstr(c_opts -> KaosCleaner.process_dataset_with_options(c_eu, c_opts, schema, array), opts)
            end
            check_rc(rc, "eu opts: $opts")
        end
    end

    # 5. Sensor/IMU timestamps, epoch conversion, and Arrow round-trip
    imu = joinpath(tmpdir, "trace_imu.csv")
    write(imu, "t,stamp,wall,accel\n" *
               "2024-01-01T10:00:00.000100,1700000000000000001,1700000000.25,1.0\n" *
               "2024-01-01 10:00:00.000200,1700000000000000002,1700000000.5,\n" *
               "2024-01-01T10:00:00.0003,1700000000000000003,1700000001,3.0\n")

    with_arrow_pair(release_on_exit = false) do schema, array
        opts = """{"epoch": {"stamp": "ns", "wall": "s"}, "impute": {"accel": "interpolate"}}"""
        rc = with_cstr(imu) do c_imu
            with_cstr(c_opts -> KaosCleaner.process_dataset_with_options(c_imu, c_opts, schema, array), opts)
        end
        check_rc(rc, "imu parse")

        with_arrow_pair() do out_schema, out_array
            rc2 = with_cstr(c_empty -> KaosCleaner.kaos_clean_arrow(schema, array, c_empty, out_schema, out_array), "")
            check_rc(rc2, "imu kaos_clean_arrow")
        end
    end

    # 6. Outliers, time-weighted interpolation, and resampling
    for opts in (
        """{"epoch": {"stamp": "ns"}, "time_column": "stamp", "outliers": "hampel", "impute": "interpolate", "resample": "1ms"}""",
        """{"epoch": {"stamp": "ns"}, "time_column": "stamp", "outliers": {"accel": "mad"}, "resample": "1ms", "resample_method": "mean"}""",
        """{"epoch": {"stamp": "ns"}, "time_column": "stamp", "outliers": "zscore", "resample": "1ms", "resample_method": "last"}""",
        """{"outliers": "iqr"}"""
    )
        with_arrow_pair() do schema, array
            rc = with_cstr(imu) do c_imu
                with_cstr(c_opts -> KaosCleaner.process_dataset_with_options(c_imu, c_opts, schema, array), opts)
            end
            check_rc(rc, "outlier/resample: $opts")
        end
    end

    # 7. Stateful session (valid batch followed by schema-mismatch error batch)
    id = with_cstr(c_opts -> KaosCleaner.kaos_session_open(c_opts), """{"impute": "ffill", "source_row": true}""")
    id > 0 || error("precompile trace failed (session_open): ", unsafe_string(KaosCleaner.kaos_last_error()))
    try
        for (idx, file) in enumerate((path, messy))
            with_arrow_pair() do schema, array
                rc_in = with_cstr(c_file -> KaosCleaner.process_dataset(c_file, schema, array), file)
                check_rc(rc_in, "session input $idx")

                with_arrow_pair() do out_schema, out_array
                    rc_sess = KaosCleaner.kaos_session_clean(id, schema, array, out_schema, out_array)
                    if idx == 1
                        check_rc(rc_sess, "session batch 1")
                    else
                        rc_sess != 0 || error("expected schema mismatch error on session batch 2")
                        unsafe_string(KaosCleaner.kaos_last_error())
                    end
                end
            end
        end
    finally
        KaosCleaner.kaos_session_close(id)
    end

    # 8. In-memory Arrow round-trip across all column types
    for opts in ("", """{"impute": "zero"}""")
        with_arrow_pair(release_on_exit = false) do schema, array
            rc1 = with_cstr(c_path -> KaosCleaner.process_dataset(c_path, schema, array), path)
            check_rc(rc1, "arrow round-trip export")

            with_arrow_pair() do out_schema, out_array
                rc2 = with_cstr(c_opts -> KaosCleaner.kaos_clean_arrow(schema, array, c_opts, out_schema, out_array), opts)
                check_rc(rc2, "arrow round-trip import: $opts")
            end
        end
    end

    # 9. Chunked ArrowArrayStream + late-row type coercion fallback
    misfit = joinpath(tmpdir, "trace_misfit.csv")
    open(misfit, "w") do io
        println(io, "n,when,label")
        for i in 1:(KaosCleaner.SAMPLE_ROWS + 5_000)
            late = i > KaosCleaner.SAMPLE_ROWS
            println(io, late ? "$(i).5" : string(i), ",", late ? "soon" : "2024-01-02T10:30:00", ",x", i)
        end
    end

    for (file, opts) in ((big, ""), (big, """{"impute": "ffill", "source_row": true}"""), (misfit, ""))
        st  = Ptr{ArrowArrayStream}(Libc.calloc(1, sizeof(ArrowArrayStream)))
        sch = Ptr{ArrowSchema}(Libc.calloc(1, sizeof(ArrowSchema)))
        arr = Ptr{ArrowArray}(Libc.calloc(1, sizeof(ArrowArray)))
        try
            rc = with_cstr(file) do c_file
                with_cstr(c_opts -> KaosCleaner.kaos_open_stream(c_file, c_opts, Int64(256 * 1024), Ptr{Cvoid}(st)), opts)
            end
            check_rc(rc, "open_stream: $file")

            s = unsafe_load(st)
            ccall(s.get_schema, Cint, (Ptr{ArrowArrayStream}, Ptr{ArrowSchema}), st, sch) == 0 ||
                error("get_schema failed")
            while ccall(s.get_next, Cint, (Ptr{ArrowArrayStream}, Ptr{ArrowArray}), st, arr) == 0
                unsafe_load(arr).release == C_NULL && break
                ccall(unsafe_load(arr).release, Cvoid, (Ptr{ArrowArray},), arr)
            end
            unsafe_load(sch).release == C_NULL || ccall(unsafe_load(sch).release, Cvoid, (Ptr{ArrowSchema},), sch)
            unsafe_load(st).release == C_NULL  || ccall(unsafe_load(st).release, Cvoid, (Ptr{ArrowArrayStream},), st)
        finally
            foreach(Libc.free, (st, sch, arr))
        end
    end
    unsafe_string(KaosCleaner.kaos_take_logs())

    # 10. File-not-found error path
    rc_err = with_cstr(c_bad -> KaosCleaner.process_dataset(c_bad, C_NULL, C_NULL), "does_not_exist.csv")
    rc_err != 0 || error("expected non-zero rc for missing file")
    unsafe_string(KaosCleaner.kaos_last_error())
end
