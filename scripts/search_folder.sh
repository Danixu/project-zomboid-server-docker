#!/bin/bash

# An empty folder would otherwise leave the glob unexpanded and the loops would run once
# with a path that ends in a literal "*".
shopt -s nullglob

# Function to recursively search for a folder name
search_folder() {
    local search_dir="$1"
    local items=("$search_dir"/*)
    local counter=1
    local item mod_folder source_dir dir dir_name map_dir staging
    local source_dirs map_list failed_maps

    for item in "${items[@]}"; do

        echo "Searching for maps: ($counter/${#items[@]})"

        # Check if there is a "maps" folder within the "mods" directory
        if [ -d "$item/mods" ]; then
            for mod_folder in "$item/mods"/*; do
                if [ -d "$mod_folder/media/maps" ]; then

                    # Copy maps to map folder
                    source_dirs=("$mod_folder/media/maps"/*)
                    map_dir="${STEAMAPPDIR}/media/maps"
                    failed_maps=""

                    for source_dir in "${source_dirs[@]}"; do
                        # media/maps can contain loose files; only directories are maps.
                        [ -d "$source_dir" ] || continue
                        dir_name=$(basename "$source_dir")
                        if [ ! -d "$map_dir/$dir_name" ]; then
                            echo "Found map(s). Copying $dir_name..."
                            # Copy only the map that is missing. Copying the whole folder
                            # re-copied (and overwrote) every map the mod ships as soon as
                            # a single one of them was missing.
                            # Stage the copy and move it into place only when it finished:
                            # a failed or interrupted copy must not leave a partial map
                            # that later runs treat as already installed.
                            staging="${map_dir}/.${dir_name}.copying.$$"
                            rm -rf "${staging}"
                            if cp -r "$source_dir" "${staging}" && mv "${staging}" "$map_dir/$dir_name"; then
                                echo "Successfully copied!"
                            else
                                echo "*** ERROR: could not copy the map $dir_name ***"
                                rm -rf "${staging}"
                                failed_maps+="$dir_name;"
                            fi
                        fi
                    done

                    # Adds map names to a semicolon separated list and outputs it.
                    map_list=""
                    for dir in "$mod_folder/media/maps"/*/; do
                        [ -d "$dir" ] || continue
                        dir_name=$(basename "$dir")
                        # Do not list a map that could not be copied: the INI would point
                        # at a map that is not installed.
                        case ";${failed_maps}" in *";${dir_name};"*) continue;; esac
                        map_list+="$dir_name;"
                    done
                    # Exports to .txt file to add to .ini file in entry.sh
                    echo -n "$map_list" >> "${HOMEDIR}/maps.txt"
                fi
            done
        fi
        ((counter++))
    done
}

parent_folder="$1"

if [ ! -d "$parent_folder" ]; then
    exit 1
fi

# Call the search_folder function with the provided arguments
search_folder "$parent_folder"