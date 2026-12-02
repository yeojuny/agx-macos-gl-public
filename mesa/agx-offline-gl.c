/* SPDX-License-Identifier: MIT */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "asahi/compiler/agx_compile.h"
#include "asahi/isa/disasm.h"
#include "asahi/lib/agx_tilebuffer.h"
#include "asahi/lib/agx_uvs.h"
#include "compiler/glsl_types.h"
#include "compiler/nir/nir.h"
#include "compiler/spirv/nir_spirv.h"
#include "util/os_file.h"

static unsigned
slot_count(const struct glsl_type *type, bool bindless)
{
   (void)bindless;
   return glsl_count_attribute_slots(type, false);
}

/* The fixtures use gl_VertexID, gl_Position and one single-sample RGBA8 target. */
static void
lower_graphics_io(nir_shader *shader)
{
   NIR_PASS(_, shader, nir_lower_variable_initializers, nir_var_function_temp);
   NIR_PASS(_, shader, nir_lower_returns);
   NIR_PASS(_, shader, nir_inline_functions);
   nir_remove_non_entrypoints(shader);
   NIR_PASS(_, shader, nir_lower_variable_initializers, nir_var_all);
   NIR_PASS(_, shader, nir_split_per_member_structs);
   NIR_PASS(_, shader, nir_opt_deref);
   NIR_PASS(_, shader, nir_remove_dead_derefs);
   NIR_PASS(_, shader, nir_remove_dead_variables,
            nir_var_shader_in | nir_var_shader_out, NULL);
   NIR_PASS(_, shader, nir_lower_system_values);
   NIR_PASS(_, shader, nir_lower_io_vars_to_temporaries,
            nir_shader_get_entrypoint(shader), nir_var_shader_out);
   NIR_PASS(_, shader, nir_split_var_copies);
   NIR_PASS(_, shader, nir_lower_var_copies);
   NIR_PASS(_, shader, nir_lower_vars_to_ssa);
   NIR_PASS(_, shader, nir_opt_dce);
   NIR_PASS(_, shader, nir_lower_io, nir_var_shader_in | nir_var_shader_out,
            slot_count, nir_lower_io_lower_64bit_to_32 |
                        nir_lower_io_use_interpolated_input_intrinsics);
   NIR_PASS(_, shader, nir_opt_constant_folding);
   nir_shader_gather_info(shader, nir_shader_get_entrypoint(shader));
   agx_preprocess_nir(shader);

   if (shader->info.stage == MESA_SHADER_VERTEX) {
      struct agx_unlinked_uvs_layout layout = {0};
      NIR_PASS(_, shader, agx_nir_lower_uvs, &layout);
   } else {
      const enum pipe_format format = PIPE_FORMAT_R8G8B8A8_UNORM;
      struct agx_tilebuffer_layout layout =
         agx_build_tilebuffer_layout(&format, 1, 1, false);
      bool translucent = false;
      NIR_PASS(_, shader, agx_nir_lower_tilebuffer, &layout, NULL, NULL, NULL,
               &translucent);
      NIR_PASS(_, shader, agx_nir_lower_interpolation);
   }
   nir_validate_shader(shader, "before offline AGX code generation");
}

static bool
write_binary(const char *path, const void *data, size_t size)
{
   FILE *file = fopen(path, "wb");
   if (!file) {
      perror(path);
      return false;
   }
   bool complete = fwrite(data, 1, size, file) == size;
   if (fclose(file) || !complete) {
      perror(path);
      return false;
   }
   return true;
}

int
main(int argc, char **argv)
{
   if (argc != 4 || (strcmp(argv[1], "vert") && strcmp(argv[1], "frag"))) {
      fprintf(stderr, "usage: agx-offline-gl {vert|frag} input.spv output.agx\n");
      return EXIT_FAILURE;
   }
   mesa_shader_stage stage = !strcmp(argv[1], "vert") ? MESA_SHADER_VERTEX
                                                       : MESA_SHADER_FRAGMENT;
   size_t size = 0;
   uint32_t *words = (uint32_t *)os_read_file(argv[2], &size);
   if (!words) {
      perror(argv[2]);
      return EXIT_FAILURE;
   }
   if (size < 5 * sizeof(*words) || size % sizeof(*words) ||
       words[0] != UINT32_C(0x07230203)) {
      fprintf(stderr, "invalid SPIR-V module\n");
      free(words);
      return EXIT_FAILURE;
   }

   glsl_type_singleton_init_or_ref();
   const struct spirv_to_nir_options options = {.environment = NIR_SPIRV_OPENGL};
   nir_shader *shader = spirv_to_nir(words, size / sizeof(*words), NULL, stage,
                                     "main", &options, &agx_nir_options);
   free(words);
   if (!shader) {
      fprintf(stderr, "Mesa failed to translate the OpenGL SPIR-V module\n");
      glsl_type_singleton_decref();
      return EXIT_FAILURE;
   }
   lower_graphics_io(shader);
   struct agx_shader_key key = {0};
   struct agx_shader_part compiled = {0};
   agx_compile_shader_nir(shader, &key, &compiled);
   ralloc_free(shader);
   glsl_type_singleton_decref();

   const struct agx_shader_info *info = &compiled.info;
   bool ok = compiled.binary && info->stage == stage && info->main_size &&
             info->main_offset <= info->binary_size &&
             info->main_size <= info->binary_size - info->main_offset;
   if (ok) {
      const uint8_t *main_code = (const uint8_t *)compiled.binary + info->main_offset;
      /* The Mesa disassembler reads whole words, even for a short instruction. */
      uint8_t *padded = calloc(1, (size_t)info->main_size + 32);
      ok = padded != NULL;
      if (padded) {
         memcpy(padded, main_code, info->main_size);
         ok = !agx2_disassemble(padded, info->main_size, stdout);
         free(padded);
      }
   }
   if (ok) {
      ok = write_binary(argv[3], compiled.binary, info->binary_size);
      fprintf(stderr, "%s binary=%u main_offset=%u main_size=%u gprs=%u\n",
              argv[1], info->binary_size, info->main_offset, info->main_size,
              info->nr_gprs);
   }
   free(compiled.binary);
   return ok ? EXIT_SUCCESS : EXIT_FAILURE;
}
