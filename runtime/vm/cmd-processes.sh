for p in /proc/[0-9]*; do
  c=$(cat "$p/comm" 2>/dev/null)
  case "$c" in
    SpringBoard|backboardd|runningboardd|launchd)
      state=$(sed 's/.*) //' "$p/stat" 2>/dev/null | cut -d' ' -f1)
      threads=$(ls "$p/task" 2>/dev/null | wc -l)
      wchan=$(cat "$p/wchan" 2>/dev/null)
      echo "$p $c state=$state threads=$threads wchan=$wchan"
      ;;
  esac
done
