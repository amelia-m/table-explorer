# ============================================================
# utils_file_readers.R - File Format Readers
# ============================================================
#
# @noRd

# ── Supported file extensions ──────────────────────────────────

supported_extensions <- c(
  ".csv",
  ".tsv",
  ".txt",
  ".xlsx",
  ".xls",
  ".xlsm",
  ".ods",
  ".parquet",
  ".json",
  ".ndjson",
  ".sav",
  ".por",
  ".sas7bdat",
  ".xpt",
  ".dta",
  ".rds",
  ".rdata",
  ".rda",
  ".mdb",
  ".accdb"
)

# ── Multi-format file reader dispatcher ────────────────────────

read_table_file <- function(
  path,
  name,
  notify_fn = message,
  excel_types = excel_type_guess_default,
  include_hidden = TRUE,
  skip_sheets = character(0)
) {
  ext <- tolower(tools::file_ext(name))
  if (!startsWith(ext, ".")) {
    ext <- paste0(".", ext)
  }

  result <- tryCatch(
    switch(
      ext,
      ".csv" = list(
        tables = setNames(
          list(
            read.csv(path, stringsAsFactors = FALSE, check.names = FALSE)
          ),
          tools::file_path_sans_ext(name)
        )
      ),

      ".tsv" = ,
      ".txt" = list(
        tables = setNames(
          list(
            read.delim(path, stringsAsFactors = FALSE, check.names = FALSE)
          ),
          tools::file_path_sans_ext(name)
        )
      ),

      ".xlsx" = ,
      ".xls" = ,
      ".xlsm" = read_excel_file(
        path,
        name,
        notify_fn,
        excel_types,
        include_hidden = include_hidden,
        skip_sheets = skip_sheets
      ),

      ".ods" = read_ods_file(path, name, notify_fn),

      ".parquet" = read_parquet_file(path, name, notify_fn),

      ".json" = read_json_file(path, name, notify_fn),

      ".ndjson" = read_ndjson_file(path, name, notify_fn),

      ".sav" = read_haven_file(path, name, "sav", notify_fn),
      ".por" = read_haven_file(path, name, "por", notify_fn),
      ".sas7bdat" = read_haven_file(path, name, "sas", notify_fn),
      ".xpt" = read_haven_file(path, name, "xpt", notify_fn),
      ".dta" = read_haven_file(path, name, "dta", notify_fn),

      ".rds" = read_rds_file(path, name, notify_fn),
      ".rdata" = ,
      ".rda" = read_rdata_file(path, name, notify_fn),

      ".mdb" = ,
      ".accdb" = {
        # One Jackcess open for the table list and the declared links. A
        # promise, so it opens on first use: read_access_db() fetches the
        # jars on a first upload
        delayedAssign("catalog", access_catalog_jackcess(path))
        tbls <- read_access_db(path, notify_fn, catalog$tables)
        list(
          tables = tbls,
          relationships = if (length(tbls) > 0) {
            access_relationships(path, notify_fn, catalog$relationships)
          } else {
            list()
          }
        )
      },

      {
        notify_fn(paste0("Unsupported file format: ", ext))
        list(tables = list())
      }
    ),
    error = function(e) {
      notify_fn(paste0("Error reading ", name, ": ", conditionMessage(e)))
      list(tables = list())
    }
  )

  if (is.null(result$tables)) {
    result$tables <- list()
  }
  result
}

# ── Excel reader ───────────────────────────────────────────────

# How readxl decides each column's type. readxl's own default looks at the
# first 1000 rows only, so a column that is numeric for 1000 rows and holds
# text further down has those later values read as missing, silently, and
# the dictionary then reports them as missing data.
#   all     guess from every row: correct, and slower on very large sheets
#   sample  readxl's default, the first 1000 rows
#   text    read every column as text and let the app's own profiling
#           describe it; nothing can be lost to a wrong guess
excel_type_guesses <- c("all", "sample", "text")
# The first 1000 rows, for a fast first load (Amelia, 2026-10-16: the app
# should still prioritise speed, "but with warnings and options to use more
# thorough/slower procedures"). The warning is the other half of the
# default: any sheet longer than the guess window says so when it loads, so
# nobody is relying on a 1000-row guess without knowing it.
excel_type_guess_default <- "sample"
# readxl's own guess window. Named so the warning and the default agree.
excel_guess_rows <- 1000L
# Excel's own row limit (2^20), so "every row" is exact for any sheet Excel
# can hold. readxl caps guess_max at .Machine$integer.max %/% 100 with a
# warning, which this stays well under.
excel_max_rows <- 1048576L

# Each sheet's visibility, read from the workbook's own sheet list
# (xl/workbook.xml), in workbook order: a named character vector of
# "visible", "hidden" or "veryHidden" (hidden so that only VBA can show it
# again). readxl lists every sheet whatever its state and cannot say which
# are hidden. NULL when the file is not a zipped workbook (.xls) or the list
# cannot be read, in which case callers load every sheet and say why.
excel_sheet_visibility <- function(path) {
  tmp <- tempfile("xlsx_")
  on.exit(unlink(tmp, recursive = TRUE), add = TRUE)
  wb_xml <- tryCatch(
    suppressWarnings(utils::unzip(
      path,
      files = "xl/workbook.xml",
      exdir = tmp
    )),
    error = function(e) character(0)
  )
  if (length(wb_xml) != 1 || !file.exists(wb_xml)) {
    return(NULL)
  }
  xml <- paste(
    readLines(wb_xml, warn = FALSE, encoding = "UTF-8"),
    collapse = ""
  )
  parse_workbook_sheets(xml)
}

# The <sheet> entries of a workbook.xml string, as excel_sheet_visibility()
# returns them, or NULL when there are none or one has no name. Regex, not an
# XML parser, to avoid a dependency; so it accepts what writers are known to
# vary: a namespace prefix on the element (`<x:sheet>`, from some .NET
# writers), either quote style on attributes, and numeric character
# references in names as well as the five named ones.
parse_workbook_sheets <- function(xml) {
  tags <- regmatches(
    xml,
    gregexpr("<(?:[A-Za-z_][\\w.-]*:)?sheet\\s[^>]*>", xml, perl = TRUE)
  )[[1]]
  if (length(tags) == 0) {
    return(NULL)
  }
  attr_of <- function(tag, attr) {
    pat <- paste0("\\s", attr, "\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')")
    m <- regmatches(tag, regexec(pat, tag, perl = TRUE))[[1]]
    if (length(m) < 3) {
      return(NA_character_)
    }
    if (nzchar(m[2]) || !nzchar(m[3])) m[2] else m[3]
  }
  nms <- xml_unescape(vapply(
    tags,
    attr_of,
    character(1),
    "name",
    USE.NAMES = FALSE
  ))
  state <- vapply(tags, attr_of, character(1), "state", USE.NAMES = FALSE)
  state[is.na(state)] <- "visible"
  if (anyNA(nms)) {
    return(NULL)
  }
  stats::setNames(state, nms)
}

# XML character references back to text: numeric (`&#38;`, `&#x26;`) first,
# then the five named entities, `&amp;` last so `&amp;lt;` stays `&lt;`.
xml_unescape <- function(x) {
  m <- gregexpr("&#(x[0-9A-Fa-f]+|[0-9]+);", x, perl = TRUE)
  regmatches(x, m) <- lapply(regmatches(x, m), function(ents) {
    vapply(
      ents,
      function(e) {
        code <- substr(e, 3, nchar(e) - 1)
        n <- if (startsWith(code, "x")) {
          strtoi(substring(code, 2), 16L)
        } else {
          strtoi(code, 10L)
        }
        intToUtf8(n)
      },
      character(1),
      USE.NAMES = FALSE
    )
  })
  x <- gsub("&lt;", "<", x, fixed = TRUE)
  x <- gsub("&gt;", ">", x, fixed = TRUE)
  x <- gsub("&quot;", "\"", x, fixed = TRUE)
  x <- gsub("&apos;", "'", x, fixed = TRUE)
  gsub("&amp;", "&", x, fixed = TRUE)
}

# The hidden sheets of a workbook, named by sheet with their state: an empty
# vector when none are hidden, NULL when that cannot be told (an .xls file, an
# unreadable sheet list, or names that do not match readxl's list exactly, so
# a sheet is never mistaken for another). Callers say so on NULL rather than
# treating it as "none hidden".
excel_hidden_sheets <- function(path, sheets = readxl::excel_sheets(path)) {
  vis <- excel_sheet_visibility(path)
  if (is.null(vis) || !identical(names(vis), sheets)) {
    return(NULL)
  }
  vis[vis != "visible"]
}

read_excel_file <- function(
  path,
  name,
  notify_fn,
  excel_types = excel_type_guess_default,
  include_hidden = TRUE,
  skip_sheets = character(0)
) {
  excel_types <- match.arg(excel_types, excel_type_guesses)
  if (!requireNamespace("readxl", quietly = TRUE)) {
    notify_fn(
      "Install the 'readxl' package to read Excel files: install.packages('readxl')"
    )
    return(list(tables = list()))
  }
  # skip_sheets: sheets not to load, by name, for a caller that has already
  # read the workbook's visibility (the upload module) and need not read it
  # again.
  all_sheets <- readxl::excel_sheets(path)
  sheets <- setdiff(all_sheets, skip_sheets)
  # include_hidden: TRUE loads every sheet, FALSE only visible ones, or a
  # character vector names the hidden sheets to load alongside the visible.
  if (!isTRUE(include_hidden)) {
    hidden <- excel_hidden_sheets(path, all_sheets)
    if (is.null(hidden)) {
      notify_fn(paste0(
        "Could not tell which sheets in '",
        name,
        "' are hidden, so every sheet was loaded."
      ))
    } else {
      keep_hidden <- if (is.character(include_hidden)) {
        include_hidden
      } else {
        character(0)
      }
      sheets <- setdiff(sheets, setdiff(names(hidden), keep_hidden))
    }
  }
  base <- tools::file_path_sans_ext(name)
  tbls <- list()
  for (s in sheets) {
    # readxl warns once per value it could not read as the guessed type and
    # sets that value to missing. Count those warnings rather than letting
    # them vanish, because each one is a value the user never sees.
    lost <- 0L
    df <- tryCatch(
      withCallingHandlers(
        as.data.frame(switch(
          excel_types,
          all = readxl::read_excel(path, sheet = s, guess_max = excel_max_rows),
          sample = readxl::read_excel(path, sheet = s),
          text = readxl::read_excel(path, sheet = s, col_types = "text")
        )),
        warning = function(w) {
          if (grepl("^Expecting ", conditionMessage(w))) {
            lost <<- lost + 1L
            invokeRestart("muffleWarning")
          }
        }
      ),
      error = function(e) {
        notify_fn(paste0(
          "Could not read sheet '",
          s,
          "': ",
          conditionMessage(e)
        ))
        NULL
      }
    )
    # Said whether or not anything was lost: a guess from the first rows
    # can be wrong without readxl noticing, for instance a column of codes
    # that is all digits for 1000 rows and has leading zeros later.
    if (
      identical(excel_types, "sample") &&
        !is.null(df) &&
        nrow(df) > excel_guess_rows
    ) {
      notify_fn(sprintf(
        paste(
          "Sheet '%s' has %s rows; column types were guessed from the first",
          "%s. If a column changes type further down, choose 'Guess from",
          "every row' under Excel column types and add the file again."
        ),
        s,
        format(nrow(df), big.mark = ","),
        format(excel_guess_rows, big.mark = ",")
      ))
    }
    if (lost > 0L) {
      notify_fn(sprintf(
        paste(
          "Sheet '%s': %d value%s could not be read as the type guessed for",
          "%s column and %s set to missing. Choose 'Guess from every row' or",
          "'Read every column as text' under Excel column types and add the",
          "file again to keep them."
        ),
        s,
        lost,
        if (lost == 1L) "" else "s",
        if (lost == 1L) "its" else "their",
        if (lost == 1L) "was" else "were"
      ))
    }
    if (!is.null(df) && nrow(df) > 0) {
      tname <- if (length(sheets) == 1) {
        base
      } else {
        paste0(base, "_", janitor::make_clean_names(s))
      }
      tbls[[tname]] <- df
    }
  }
  list(tables = tbls)
}

# ── ODS reader ─────────────────────────────────────────────────

read_ods_file <- function(path, name, notify_fn) {
  if (!requireNamespace("readODS", quietly = TRUE)) {
    notify_fn(
      "Install the 'readODS' package to read ODS files: install.packages('readODS')"
    )
    return(list(tables = list()))
  }
  sheets <- readODS::list_ods_sheets(path)
  base <- tools::file_path_sans_ext(name)
  tbls <- list()
  for (s in sheets) {
    df <- tryCatch(
      as.data.frame(readODS::read_ods(path, sheet = s)),
      error = function(e) {
        notify_fn(paste0(
          "Could not read sheet '",
          s,
          "': ",
          conditionMessage(e)
        ))
        NULL
      }
    )
    if (!is.null(df) && nrow(df) > 0) {
      tname <- if (length(sheets) == 1) {
        base
      } else {
        paste0(base, "_", janitor::make_clean_names(s))
      }
      tbls[[tname]] <- df
    }
  }
  list(tables = tbls)
}

# ── Parquet reader ─────────────────────────────────────────────

read_parquet_file <- function(path, name, notify_fn) {
  if (!requireNamespace("arrow", quietly = TRUE)) {
    notify_fn(
      "Install the 'arrow' package to read Parquet files: install.packages('arrow')"
    )
    return(list(tables = list()))
  }
  df <- as.data.frame(arrow::read_parquet(path))
  list(tables = setNames(list(df), tools::file_path_sans_ext(name)))
}

# ── JSON reader ────────────────────────────────────────────────

read_json_file <- function(path, name, notify_fn) {
  if (!requireNamespace("jsonlite", quietly = TRUE)) {
    notify_fn(
      "Install the 'jsonlite' package to read JSON files: install.packages('jsonlite')"
    )
    return(list(tables = list()))
  }
  raw <- jsonlite::fromJSON(path, flatten = TRUE)
  if (is.data.frame(raw)) {
    return(list(tables = setNames(list(raw), tools::file_path_sans_ext(name))))
  }
  if (is.list(raw) && all(vapply(raw, is.data.frame, logical(1)))) {
    return(list(tables = raw))
  }
  notify_fn(paste0("JSON in '", name, "' did not parse to a data frame."))
  list(tables = list())
}

# ── NDJSON reader ──────────────────────────────────────────────

read_ndjson_file <- function(path, name, notify_fn) {
  if (!requireNamespace("jsonlite", quietly = TRUE)) {
    notify_fn(
      "Install the 'jsonlite' package to read NDJSON files: install.packages('jsonlite')"
    )
    return(list(tables = list()))
  }
  df <- jsonlite::stream_in(file(path), verbose = FALSE)
  list(
    tables = setNames(list(as.data.frame(df)), tools::file_path_sans_ext(name))
  )
}

# ── Haven reader (SPSS, SAS, Stata) ───────────────────────────

read_haven_file <- function(path, name, fmt, notify_fn) {
  if (!requireNamespace("haven", quietly = TRUE)) {
    notify_fn(
      "Install the 'haven' package to read SPSS/SAS/Stata files: install.packages('haven')"
    )
    return(list(tables = list()))
  }
  df <- switch(
    fmt,
    sav = haven::read_sav(path),
    por = haven::read_por(path),
    sas = haven::read_sas(path),
    xpt = haven::read_xpt(path),
    dta = haven::read_dta(path)
  )
  df <- as.data.frame(df)
  list(tables = setNames(list(df), tools::file_path_sans_ext(name)))
}

# ── RDS reader ─────────────────────────────────────────────────

read_rds_file <- function(path, name, notify_fn) {
  obj <- readRDS(path)
  if (is.data.frame(obj)) {
    return(list(tables = setNames(list(obj), tools::file_path_sans_ext(name))))
  }
  notify_fn(paste0("RDS file '", name, "' does not contain a data frame."))
  list(tables = list())
}

# ── RData reader ───────────────────────────────────────────────

read_rdata_file <- function(path, name, notify_fn) {
  env <- new.env(parent = emptyenv())
  load(path, envir = env)
  objs <- ls(env)
  tbls <- list()
  for (nm in objs) {
    obj <- get(nm, envir = env)
    if (is.data.frame(obj)) {
      tbls[[nm]] <- obj
    }
  }
  if (length(tbls) == 0) {
    notify_fn(paste0("No data frames found in '", name, "'."))
  }
  list(tables = tbls)
}

# ── Schema file import ─────────────────────────────────────────

parse_schema_file <- function(path, name, notify_fn = message) {
  ext <- tolower(tools::file_ext(name))
  schema <- tryCatch(
    {
      if (ext %in% c("json")) {
        if (!requireNamespace("jsonlite", quietly = TRUE)) {
          notify_fn("Install 'jsonlite' to import JSON schema files.")
          return(list(tables = list(), relationships = list()))
        }
        jsonlite::fromJSON(path, simplifyVector = FALSE)
      } else if (ext %in% c("yaml", "yml")) {
        if (!requireNamespace("yaml", quietly = TRUE)) {
          notify_fn(
            "Install the 'yaml' package to import YAML schema files: install.packages('yaml')"
          )
          return(list(tables = list(), relationships = list()))
        }
        yaml::read_yaml(path)
      } else {
        notify_fn(paste0(
          "Unsupported schema format: .",
          ext,
          ". Import Schema takes a .json or .yaml schema definition. ",
          "To reload a saved session, use Export \u2192 Restore Session."
        ))
        return(list(tables = list(), relationships = list()))
      }
    },
    error = function(e) {
      notify_fn(paste0("Error parsing schema file: ", conditionMessage(e)))
      return(list(tables = list(), relationships = list()))
    }
  )

  if (is.list(schema) && !is.null(schema[["$version"]])) {
    return(parse_data_dict_schema(schema, notify_fn))
  }

  tables <- list()
  relationships <- list()
  primary_keys <- list()

  # Parse tables from schema + extract inline FK definitions
  if (!is.null(schema$tables)) {
    for (tdef in schema$tables) {
      tname <- tdef$name
      if (is.null(tname)) {
        next
      }
      cols <- tdef$columns
      if (is.null(cols)) {
        cols <- tdef$fields
      }
      if (!is.null(cols)) {
        col_names <- vapply(cols, function(c) c$name %||% "", character(1))
        col_names <- col_names[nzchar(col_names)]
        if (length(col_names) > 0) {
          df <- as.data.frame(
            matrix(nrow = 0, ncol = length(col_names)),
            stringsAsFactors = FALSE
          )
          names(df) <- col_names
          tables[[tname]] <- df
        }
        # Primary keys: a table-level primary_key list, or columns marked
        # primary_key / pk: true
        pk <- unlist(tdef$primary_key %||% tdef$primary_keys)
        if (is.null(pk) || is.logical(pk)) {
          pk <- unlist(lapply(cols, function(c) {
            if (isTRUE(c$primary_key) || isTRUE(c$pk)) c$name
          }))
        }
        if (length(pk) > 0) {
          primary_keys[[tname]] <- as.character(pk)
        }
        # Extract inline foreign_key definitions
        for (cdef in cols) {
          fk <- cdef$foreign_key
          if (!is.null(fk)) {
            rel <- list(
              from_table = tname,
              from_col = cdef$name %||% "",
              to_table = fk$table %||% "",
              to_col = fk$column %||% "",
              detected_by = "schema",
              confidence = "high",
              score = 1.0,
              signals = list(schema = 1.0),
              reasons = "schema-defined"
            )
            if (nzchar(rel$from_table) && nzchar(rel$to_table)) {
              relationships[[length(relationships) + 1]] <- rel
            }
          }
        }
      }
    }
  }

  # Parse top-level relationships array (if present)
  if (!is.null(schema$relationships)) {
    for (rdef in schema$relationships) {
      rel <- list(
        from_table = rdef$from_table %||% rdef$from %||% "",
        from_col = rdef$from_column %||% rdef$from_col %||% "",
        to_table = rdef$to_table %||% rdef$to %||% "",
        to_col = rdef$to_column %||% rdef$to_col %||% "",
        detected_by = "schema",
        confidence = "high",
        score = 1.0,
        signals = list(schema = 1.0),
        reasons = "schema-defined"
      )
      if (nzchar(rel$from_table) && nzchar(rel$to_table)) {
        relationships[[length(relationships) + 1]] <- rel
      }
    }
  }

  list(
    tables = tables,
    relationships = relationships,
    primary_keys = primary_keys
  )
}

# ── data-dict YAML ─────────────────────────────────────────────
# A data-dict.yaml file (https://data-dict.tidyverse.org/; see
# generate_data_dict_yaml() in utils_export.R): tables and columns, joins as
# declared relationships, and labels, descriptions, details, units, allowed
# values and display: restricted as dictionary entries.
data_dict_empty_column <- function(type) {
  type <- type %||% "string"
  if (startsWith(type, "number")) {
    return(numeric(0))
  }
  switch(
    type,
    boolean = logical(0),
    date = as.Date(character(0)),
    datetime = as.POSIXct(character(0), tz = "UTC"),
    character(0)
  )
}

parse_data_dict_schema <- function(schema, notify_fn = message) {
  txt <- function(x) {
    if (is.null(x)) {
      ""
    } else {
      trimws(paste(as.character(unlist(x)), collapse = " "))
    }
  }
  tables <- list()
  dictionary <- list()
  primary_keys <- list()
  add_entry <- function(key, def, column = FALSE) {
    e <- list()
    for (f in c("label", "description", "details")) {
      if (nzchar(txt(def[[f]]))) e[[f]] <- txt(def[[f]])
    }
    if (column) {
      if (nzchar(txt(def$units))) {
        e$units <- txt(def$units)
      }
      if (!is.null(def$values)) {
        e$values <- dict_format_values(def$values)
      }
      if (identical(def$display, "restricted")) {
        e[["private"]] <- TRUE
        e$private_source <- "import"
      }
    }
    if (length(e)) dictionary[[key]] <<- e
  }
  table_defs <- schema$tables %||% list()
  # A single-table dictionary is documented at the top level (spec S16)
  if (length(table_defs) == 1) {
    for (f in c("label", "description", "details")) {
      table_defs[[1]][[f]] <- table_defs[[1]][[f]] %||% schema[[f]]
    }
  }
  for (tdef in table_defs) {
    tname <- tdef$name
    if (is.null(tname) || !nzchar(tname)) {
      next
    }
    add_entry(dict_key(tname), tdef)
    cols <- list()
    for (cdef in tdef$columns %||% list()) {
      cn <- cdef$name
      if (is.null(cn) || !nzchar(cn)) {
        next
      }
      # Empty columns of the declared type, so a re-export keeps the types
      cols[[cn]] <- data_dict_empty_column(cdef$type)
      add_entry(dict_key(tname, cn), cdef, column = TRUE)
      if ("primary_key" %in% unlist(cdef$constraints)) {
        primary_keys[[tname]] <- c(primary_keys[[tname]], cn)
      }
    }
    # A data-dict file lists every key, so a table without one has none
    if (is.null(primary_keys[[tname]])) {
      primary_keys[tname] <- list(character(0))
    }
    tables[[tname]] <- if (length(cols)) {
      as.data.frame(cols, stringsAsFactors = FALSE, check.names = FALSE)
    } else {
      data.frame()
    }
  }

  relationships <- list()
  skipped <- 0L
  for (rdef in schema$relationships %||% list()) {
    m <- regmatches(
      rdef$join %||% "",
      regexec(
        "^\\s*([^.\\s]+)\\.([^=\\s]+)\\s*=\\s*([^.\\s]+)\\.([^=\\s]+)\\s*$",
        rdef$join %||% "",
        perl = TRUE
      )
    )[[1]]
    if (length(m) != 5) {
      skipped <- skipped + 1L
      next
    }
    aliases <- rdef$aliases %||% list()
    side <- function(x) aliases[[x]] %||% x
    left <- list(table = side(m[2]), col = m[3])
    right <- list(table = side(m[4]), col = m[5])
    # The link points from the "many" side to the "one" side
    if (identical(rdef$cardinality, "one-to-many")) {
      tmp <- left
      left <- right
      right <- tmp
    }
    relationships[[length(relationships) + 1]] <- list(
      from_table = left$table,
      from_col = left$col,
      to_table = right$table,
      to_col = right$col,
      detected_by = "schema",
      confidence = "high",
      score = 1.0,
      signals = list(schema = 1.0),
      reasons = "declared in data-dict"
    )
  }
  if (skipped > 0) {
    notify_fn(sprintf(
      "%d data-dict relationship(s) skipped: only joins of the form a.x = b.y are read.",
      skipped
    ))
  }

  # Candidates this app wrote into its own namespaced block. They come
  # back as detected links awaiting review, never as declared ones: an
  # unconfirmed guess that survives a round trip must still be reviewed.
  ext <- schema[["x-tableexplorer"]]
  n_cand <- 0L
  for (cdef in ext$candidate_relationships %||% list()) {
    if (
      is.null(cdef$from_table) ||
        is.null(cdef$from_col) ||
        is.null(cdef$to_table) ||
        is.null(cdef$to_col)
    ) {
      next
    }
    n_cand <- n_cand + 1L
    relationships[[length(relationships) + 1]] <- list(
      from_table = txt(cdef$from_table),
      from_col = txt(cdef$from_col),
      to_table = txt(cdef$to_table),
      to_col = txt(cdef$to_col),
      detected_by = txt(cdef$detected_by %||% "import"),
      confidence = txt(cdef$confidence %||% "low"),
      score = suppressWarnings(as.numeric(cdef$score %||% NA_real_)),
      signals = list(),
      reasons = c(
        "candidate carried through a data-dict round trip",
        if (nzchar(txt(cdef$evidence))) txt(cdef$evidence)
      )
    )
  }
  if (n_cand > 0) {
    notify_fn(sprintf(
      "%d candidate link(s) read back from this file: still to review, not declared.",
      n_cand
    ))
  }
  list(
    tables = tables,
    relationships = relationships,
    dictionary = dictionary,
    primary_keys = primary_keys
  )
}

# Add imported dictionary entries (keyed by the imported names, cleaned the
# way table and column names are) without overwriting non-empty user edits
merge_dictionary <- function(current, imported) {
  current <- current %||% list()
  for (k in names(imported)) {
    parts <- strsplit(k, "|", fixed = TRUE)[[1]]
    # One name at a time: cleaned together, a column named like its table
    # would be made unique ("status|status_2")
    ck <- paste(vapply(parts, janitor::make_clean_names, ""), collapse = "|")
    e <- current[[ck]] %||% list()
    # The user's own Private / Not private choice wins; a file that marks a
    # column restricted still overrides an automatic flag the user rejected
    decided <- !is.null(e[["private"]])
    for (f in setdiff(names(imported[[k]]), "private_source")) {
      if (f == "private" && decided) {
        next
      }
      have <- e[[f]]
      empty <- is.null(have) || (is.character(have) && !nzchar(have))
      if (
        f == "label" && !is.null(e$business_name) && nzchar(e$business_name)
      ) {
        empty <- FALSE
      }
      if (empty) {
        e[[f]] <- imported[[k]][[f]]
        if (f == "private") e$private_source <- imported[[k]]$private_source
      }
    }
    current[[ck]] <- e
  }
  current
}

# ── App export detection ─────────────────────────────────────
# Returns a label if a data frame has exactly the column layout of one of this
# app's CSV exports (Relationships CSV, table details CSV), else NULL. The
# whole header must match so real mapping tables with some of these column
# names (from_table, to_table, ...) are still loaded as data.

app_export_signatures <- list(
  "relationships list" = c(
    "from_table",
    "from_col",
    "to_table",
    "to_col",
    "detected_by",
    "confidence",
    "score",
    "signals",
    "reasons"
  ),
  "table details" = c(
    "table",
    "table_rows",
    "table_cols",
    "column",
    "type",
    "non_null",
    "unique_vals",
    "is_pk",
    "is_fk"
  )
)

detect_app_export <- function(df) {
  cols <- janitor::make_clean_names(names(df))
  for (kind in names(app_export_signatures)) {
    sig <- app_export_signatures[[kind]]
    # Relationships CSVs gained a review "status" and then a "source" column;
    # accept every version
    optional <- c("status", "source")
    if (all(sig %in% cols) && all(setdiff(cols, sig) %in% optional)) {
      return(kind)
    }
  }
  NULL
}

# ── Access database support ──────────────────────────────────

# Persistent per-user cache. Uploads land in a fresh temp dir each time, so
# keeping the jars next to the uploaded file re-downloaded them on every upload.
access_jar_dir <- function() {
  file.path(tools::R_user_dir("tableexplorer", "cache"), "access_jars")
}

ucanaccess_jars <- list(
  list(
    file = "ucanaccess-5.0.1.jar",
    url = "https://repo1.maven.org/maven2/net/sf/ucanaccess/ucanaccess/5.0.1/ucanaccess-5.0.1.jar"
  ),
  list(
    file = "jackcess-4.0.1.jar",
    url = "https://repo1.maven.org/maven2/com/healthmarketscience/jackcess/jackcess/4.0.1/jackcess-4.0.1.jar"
  ),
  list(
    file = "commons-lang3-3.12.0.jar",
    url = "https://repo1.maven.org/maven2/org/apache/commons/commons-lang3/3.12.0/commons-lang3-3.12.0.jar"
  ),
  list(
    file = "commons-logging-1.2.jar",
    url = "https://repo1.maven.org/maven2/commons-logging/commons-logging/1.2/commons-logging-1.2.jar"
  ),
  # 2.5.2, not 2.7.x: UCanAccess 5.0.1 ships against 2.5, and HSQLDB 2.7
  # refuses to resolve its Java routines unless hsqldb.method_class_names
  # is set, which floods the console with
  # "user lacks privilege or object not found:
  #  net.ucanaccess.converters.Functions" for every Access function
  list(
    file = "hsqldb-2.5.2.jar",
    url = "https://repo1.maven.org/maven2/org/hsqldb/hsqldb/2.5.2/hsqldb-2.5.2.jar"
  )
)

ensure_ucanaccess_jars <- function(jar_dir, notify_fn) {
  if (!dir.exists(jar_dir)) {
    dir.create(jar_dir, recursive = TRUE, showWarnings = FALSE)
  }
  for (j in ucanaccess_jars) {
    dest <- file.path(jar_dir, j$file)
    if (!file.exists(dest)) {
      notify_fn(paste0("Downloading ", j$file, "..."))
      tryCatch(
        utils::download.file(j$url, dest, mode = "wb", quiet = TRUE),
        error = function(e) {
          notify_fn(paste0(
            "Failed to download ",
            j$file,
            ": ",
            conditionMessage(e)
          ))
        }
      )
    }
  }
  jar_paths <- file.path(
    jar_dir,
    vapply(ucanaccess_jars, `[[`, character(1), "file")
  )
  all(file.exists(jar_paths))
}

# ── Declared relationships in Access files ───────────────────
# Access keeps every relationship (enforced or not; the Lookup Wizard makes
# unenforced ones) in the MSysRelationships system table: one row per column
# pair, szObject/szColumn = child (FK) side, szReferencedObject/Column =
# parent, grbit bit 1 = one-to-one, bit 2 = integrity not enforced.
# Read it with Jackcess (already in the UCanAccess jar set, via rJava) or
# with mdbtools' mdb-export; either way the rows go through
# access_relationship_rels().

# rows: from access_relationship_rows_jackcess(), unless the caller has read
# them already
access_relationships <- function(
  path,
  notify_fn = message,
  rows = access_relationship_rows_jackcess(path)
) {
  if (is.null(rows)) {
    rows <- access_relationship_rows_mdbtools(path)
  }
  if (is.null(rows)) {
    notify_fn(paste0(
      "Relationships declared in ",
      basename(path),
      " could not be read (needs Java with rJava, or mdbtools), so they ",
      "will be inferred from the data instead."
    ))
    return(list())
  }
  access_relationship_rels(rows)
}

# rows: data frame with szRelationship, grbit, icolumn, szObject, szColumn,
# szReferencedObject, szReferencedColumn (MSysRelationships layout)
access_relationship_rels <- function(rows) {
  if (is.null(rows) || nrow(rows) == 0) {
    return(list())
  }
  # No name filter: a "^MSys" one dropped links to user tables such as
  # "MSystem Parts". Rows joining Access's own system tables are left out by
  # the readers, by Access's system flag: Jackcess's getRelationships() and,
  # for mdbtools, the user-table list from `mdb-tables -1`
  lapply(seq_len(nrow(rows)), function(i) {
    grbit <- suppressWarnings(as.integer(rows$grbit[i]))
    if (is.na(grbit)) {
      grbit <- 0L
    }
    enforced <- bitwAnd(grbit, 2L) == 0L
    list(
      from_table = janitor::make_clean_names(rows$szObject[i]),
      from_col = janitor::make_clean_names(rows$szColumn[i]),
      to_table = janitor::make_clean_names(rows$szReferencedObject[i]),
      to_col = janitor::make_clean_names(rows$szReferencedColumn[i]),
      detected_by = "schema",
      confidence = "high",
      score = 1.0,
      signals = list(schema = 1.0),
      reasons = if (enforced) {
        "declared in Access (integrity enforced)"
      } else {
        "declared in Access (not enforced, e.g. a lookup field)"
      },
      one_to_one = bitwAnd(grbit, 1L) != 0L
    )
  })
}

# Standard output of an mdbtools command as lines, character(0) when it
# printed nothing, NULL when the command is missing or fails
mdbtools_run <- function(cmd, args) {
  if (!nzchar(Sys.which(cmd))) {
    return(NULL)
  }
  out <- tryCatch(
    suppressWarnings(system2(cmd, args, stdout = TRUE, stderr = FALSE)),
    error = function(e) NULL
  )
  if (is.null(out) || !is.null(attr(out, "status"))) {
    return(NULL)
  }
  sub("\r$", "", out)
}

access_relationship_rows_mdbtools <- function(path) {
  out <- mdbtools_run("mdb-export", c(shQuote(path), "MSysRelationships"))
  if (length(out) == 0) {
    return(NULL)
  }
  rows <- tryCatch(
    utils::read.csv(text = out, stringsAsFactors = FALSE, check.names = FALSE),
    error = function(e) NULL
  )
  if (is.null(rows)) {
    return(NULL)
  }
  # mdb-export reads the raw table, which can also hold links between
  # Access's own system tables (navigation pane groups, for one). Keep rows
  # whose two tables are user tables: `mdb-tables -1` lists those by Access's
  # system flag, not by name, as Jackcess's getRelationships() does. If it
  # cannot run, keep every row rather than lose the user links.
  user_tables <- mdbtools_run("mdb-tables", c("-1", shQuote(path)))
  if (!is.null(user_tables)) {
    keep <- rows$szObject %in%
      user_tables &
      rows$szReferencedObject %in% user_tables
    rows <- rows[keep, , drop = FALSE]
  }
  rows
}

# Opens the file read-only with Jackcess (in the UCanAccess jar set, via
# rJava) and returns fn(db). NULL when Jackcess cannot be reached or the
# file cannot be opened.
with_jackcess_db <- function(path, fn) {
  if (!requireNamespace("rJava", quietly = TRUE)) {
    return(NULL)
  }
  jar_paths <- file.path(
    access_jar_dir(),
    vapply(ucanaccess_jars, `[[`, character(1), "file")
  )
  jar_paths <- jar_paths[file.exists(jar_paths)]
  if (!any(grepl("jackcess", jar_paths))) {
    return(NULL)
  }
  tryCatch(
    {
      rJava::.jinit()
      rJava::.jaddClassPath(jar_paths)
      builder <- rJava::.jnew(
        "com/healthmarketscience/jackcess/DatabaseBuilder",
        rJava::.jnew("java/io/File", normalizePath(path))
      )
      db <- builder$setReadOnly(TRUE)$open()
      on.exit(try(db$close(), silent = TRUE), add = TRUE)
      fn(db)
    },
    error = function(e) NULL
  )
}

jackcess_relationship_rows <- function(db) {
  rels <- db$getRelationships()
  out <- list()
  for (i in seq_len(rels$size()) - 1L) {
    r <- rels$get(i)
    # Jackcess names the parent ("one") side "from"
    parent_cols <- r$getFromColumns()
    child_cols <- r$getToColumns()
    # Same bits as MSysRelationships.grbit: 1 = one-to-one, 2 = not enforced
    flags <- as.integer(r$isOneToOne()) +
      2L * as.integer(!r$hasReferentialIntegrity())
    for (j in seq_len(child_cols$size()) - 1L) {
      out[[length(out) + 1]] <- data.frame(
        szRelationship = r$getName(),
        grbit = flags,
        icolumn = j,
        szObject = r$getToTable()$getName(),
        szColumn = child_cols$get(j)$getName(),
        szReferencedObject = r$getFromTable()$getName(),
        szReferencedColumn = parent_cols$get(j)$getName(),
        stringsAsFactors = FALSE
      )
    }
  }
  if (length(out) == 0) {
    out <- list(data.frame(
      szRelationship = character(0),
      grbit = integer(0),
      icolumn = integer(0),
      szObject = character(0),
      szColumn = character(0),
      szReferencedObject = character(0),
      szReferencedColumn = character(0)
    ))
  }
  do.call(rbind, out)
}

# User tables as Jackcess sees them: Access's system flag decides, not the
# name
jackcess_table_names <- function(db) {
  # Not $iterator(): rJava's reflection may not touch TreeMap's iterator
  arr <- rJava::.jcall(db$getTableNames(), "[Ljava/lang/Object;", "toArray")
  vapply(arr, function(o) rJava::.jcall(o, "S", "toString"), character(1))
}

access_relationship_rows_jackcess <- function(path) {
  with_jackcess_db(path, jackcess_relationship_rows)
}

access_user_tables_jackcess <- function(path) {
  with_jackcess_db(path, jackcess_table_names)
}

# Both in one open of the file. Either part is NULL when it cannot be read.
access_catalog_jackcess <- function(path) {
  with_jackcess_db(path, function(db) {
    list(
      tables = tryCatch(jackcess_table_names(db), error = function(e) NULL),
      relationships = tryCatch(
        jackcess_relationship_rows(db),
        error = function(e) NULL
      )
    )
  })
}

# Tables that load but whose names Access treats as its own (USys) or that
# look like its system tables (MSys). They are user tables, so they stay;
# the notice says why they are there.
access_lookalike_notice <- function(tnames, path, notify_fn) {
  odd <- tnames[grepl("^(MSys|USys)", tnames, ignore.case = TRUE)]
  if (length(odd) > 0) {
    notify_fn(paste0(
      basename(path),
      ": loaded ",
      length(odd),
      " table",
      if (length(odd) == 1L) "" else "s",
      " named like Access system tables (MSys or USys): ",
      paste0("'", odd, "'", collapse = ", "),
      ". Access does not mark ",
      if (length(odd) == 1L) {
        "it as a system table, so it is"
      } else {
        "them as system tables, so they are"
      },
      " kept as data."
    ))
  }
}

# jackcess_tables: from access_user_tables_jackcess(), unless the caller has
# read them already. Only the UCanAccess route uses them, after it has
# fetched the jars.
read_access_db <- function(
  path,
  notify_fn = message,
  jackcess_tables = access_user_tables_jackcess(path)
) {
  # Strategy 1: RJDBC + UCanAccess (all platforms, needs Java)
  if (requireNamespace("RJDBC", quietly = TRUE)) {
    jar_dir <- access_jar_dir()
    jars_ok <- tryCatch(
      ensure_ucanaccess_jars(jar_dir, notify_fn),
      error = function(e) FALSE
    )

    if (jars_ok) {
      jar_paths <- file.path(
        jar_dir,
        vapply(ucanaccess_jars, `[[`, character(1), "file")
      )
      # HSQLDB only resolves UCanAccess's Java routines when they are named
      # here. Harmless on versions that do not check.
      tryCatch(
        {
          if (requireNamespace("rJava", quietly = TRUE)) {
            rJava::.jcall(
              "java/lang/System",
              "S",
              "setProperty",
              "hsqldb.method_class_names",
              "net.ucanaccess.converters.*"
            )
          }
        },
        error = function(e) NULL
      )
      result <- tryCatch(
        {
          drv <- RJDBC::JDBC(
            driverClass = "net.ucanaccess.jdbc.UcanaccessDriver",
            classPath = jar_paths
          )
          jdbc_url <- paste0(
            "jdbc:ucanaccess://",
            normalizePath(path, winslash = "/")
          )
          con <- DBI::dbConnect(drv, jdbc_url)
          on.exit(
            tryCatch(DBI::dbDisconnect(con), error = function(e) NULL),
            add = TRUE
          )

          # UCanAccess already leaves out the tables Access flags as
          # system, so no name filter: "^MSys|^USys|^~" also dropped user
          # tables, without a word
          user_tables <- DBI::dbListTables(con)
          # UCanAccess neither lists nor opens a name starting with ~;
          # Jackcess shows what it skipped
          unlisted <- setdiff(jackcess_tables, user_tables)
          if (length(unlisted) > 0) {
            notify_fn(paste0(
              basename(path),
              ": could not read ",
              length(unlisted),
              " table",
              if (length(unlisted) == 1L) "" else "s",
              ", which the Access driver does not list: ",
              paste0("'", unlisted, "'", collapse = ", "),
              ".",
              if (any(startsWith(unlisted, "~"))) {
                paste0(
                  " It cannot open names starting with ~, the prefix Access ",
                  "uses for temporary objects."
                )
              }
            ))
          }

          tbls <- setNames(
            lapply(user_tables, function(tname) {
              tryCatch(
                # Not dbReadTable(): RJDBC leaves the name unquoted, so a
                # table name with a space fails. Access names cannot hold ]
                DBI::dbGetQuery(con, paste0("SELECT * FROM [", tname, "]")),
                error = function(e) {
                  notify_fn(paste0(
                    "Could not read table '",
                    tname,
                    "': ",
                    conditionMessage(e)
                  ))
                  NULL
                }
              )
            }),
            user_tables
          )
          tbls <- Filter(Negate(is.null), tbls)
          access_lookalike_notice(names(tbls), path, notify_fn)
          tbls
        },
        error = function(e) {
          notify_fn(paste0(
            "RJDBC/UCanAccess error: ",
            conditionMessage(e),
            " - is Java installed? Run `Sys.getenv('JAVA_HOME')` to check."
          ))
          NULL
        }
      )
      if (!is.null(result) && length(result) > 0) return(result)
    }
  }

  # Strategy 2: RODBC (Windows - needs Access Database Engine)
  if (
    requireNamespace("RODBC", quietly = TRUE) && .Platform$OS.type == "windows"
  ) {
    result <- tryCatch(
      {
        con <- RODBC::odbcConnectAccess2007(path)
        if (inherits(con, "RODBC")) {
          on.exit(RODBC::odbcClose(con), add = TRUE)
          tnames <- RODBC::sqlTables(con, tableType = "TABLE")$TABLE_NAME
          tbls <- setNames(
            lapply(tnames, function(tname) {
              tryCatch(
                RODBC::sqlFetch(con, tname, stringsAsFactors = FALSE),
                error = function(e) {
                  notify_fn(paste0(
                    "RODBC: could not fetch '",
                    tname,
                    "': ",
                    conditionMessage(e)
                  ))
                  NULL
                }
              )
            }),
            tnames
          )
          tbls <- Filter(Negate(is.null), tbls)
          access_lookalike_notice(names(tbls), path, notify_fn)
          tbls
        } else {
          NULL
        }
      },
      error = function(e) NULL
    )
    if (!is.null(result) && length(result) > 0) return(result)
  }

  # No strategy succeeded
  notify_fn(paste0(
    "Could not read Access file. ",
    "Install the RJDBC package (install.packages('RJDBC')) and ensure Java is available. ",
    "The required UCanAccess JARs will be downloaded automatically on first use. ",
    "On Windows, RODBC + the Microsoft Access Database Engine are also accepted."
  ))
  list()
}
