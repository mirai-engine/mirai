package bioforge_editor

import "base:runtime"
import "core:os"
import "eval"

FORTNITE_BANK_PATHS :: [2]string{
	"/home/tzbk/code/mirai/bin/fortnite-catalog/fortnite_bank.bin",
	"bin/fortnite-catalog/fortnite_bank.bin",
}

METAHUMAN_BANK_DIRS :: [2]string{
	"/home/tzbk/code/mirai/bin/metahuman-bank",
	"bin/metahuman-bank",
}

evaluate :: proc(r: ^eval.Recipe, tex_size: u32, a: runtime.Allocator) -> (eval.Evaluated_Actor, bool) {
	if r.archetype == .Fortnite_Heroic {
		for path in FORTNITE_BANK_PATHS {
			if os.exists(path) {
				context.allocator = context.temp_allocator
				if bank, berr := eval.character_bank_load(path); berr == .None {
					actor, err := eval.evaluate_fortnite_actor(&bank, r, tex_size, a)
					if err == .None {return actor, true}
				}
			}
		}
	} else if r.archetype == .Grounded {
		for dir in METAHUMAN_BANK_DIRS {
			path := dir == "bin/metahuman-bank" ? "bin/metahuman-bank/metahuman_bank.bin" : "/home/tzbk/code/mirai/bin/metahuman-bank/metahuman_bank.bin"
			if os.exists(path) {
				if bank, berr := eval.metahuman_load_file(path, context.temp_allocator); berr == .None {
					defer eval.metahuman_destroy(&bank)
					actor, err := eval.evaluate_metahuman_actor(&bank, dir, r, tex_size, a)
					if err == .None {return actor, true}
				}
			}
		}
	}
	return {}, false
}
