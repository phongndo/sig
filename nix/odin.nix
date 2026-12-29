# The pinned CoreAudio backend writes the shared device buffer even for
# periodSizeInFrames = 0. Keep Sig's block size in the client adapter.
{
  stdenv,
  runCommandCC,
  makeBinaryWrapper,
  odin,
}:
if !stdenv.hostPlatform.isDarwin then
  odin
else
  runCommandCC "sig-odin-${odin.version}"
    {
      nativeBuildInputs = [ makeBinaryWrapper ];
      inherit (odin) meta version;
    }
    ''
      root=${odin}/share
      mkdir -p "$out/bin" "$out/share/vendor"
      ln -s "$root"/{base,core,shared} "$out/share/"
      for package in "$root"/vendor/*; do
        if [[ $package != */miniaudio ]]; then
          ln -s "$package" "$out/share/vendor/"
        fi
      done
      cp -r "$root/vendor/miniaudio" "$out/share/vendor/"
      cd "$out/share/vendor/miniaudio"
      chmod -R u+w .

      # Review the CoreAudio paths and the scope of this edit on every upgrade.
      echo '6b376c7fbb1352ba1e0e432ab66069b335ea9405e45cb6c30b97ef0f3c9c3e0e  src/miniaudio.h' | sha256sum -c -

      # Keep the device's actual period readback for startup and reroutes.
      # Only the explicitly opt-in nominal-rate setter may remain.
      sed -i '
        /^static ma_result ma_get_AudioObject_closest_buffer_size_in_frames(/,/^}/d
        /^static ma_result ma_set_AudioObject_buffer_size_in_frames(/,/^}/ {
          /    ma_result result;/d
          /    result = ma_get_AudioObject_closest_buffer_size_in_frames(/,/Try setting the size of the buffer/d
          /AudioObjectSetPropertyData/d
        }
        s/ma_set_AudioObject_buffer_size_in_frames/ma_read_AudioObject_buffer_size_in_frames/g
      ' src/miniaudio.h
      test "$(grep -c 'ma_read_AudioObject_buffer_size_in_frames(' src/miniaudio.h)" = 2
      test "$(grep -Fc 'coreaudio.AudioObjectSetPropertyData)(' src/miniaudio.h)" = 1
      sed -n '/if (pData->allowNominalSampleRateChange)/,/^        } else {/p' src/miniaudio.h \
        | grep -F 'coreaudio.AudioObjectSetPropertyData)(' | grep -Fq '&sampleRateRange);'
      grep -Fq 'propAddress.mSelector = kAudioDevicePropertyBufferFrameSize;' src/miniaudio.h

      # Match Odin's universal Mach-O object, including its own stb_vorbis.
      # Put the marker in the same translation unit as miniaudio, including
      # when the linker dead-strips unreferenced sections of the CLI.
      echo '__attribute__((used)) const char sig_audio_guard[] = "sig-coreaudio-buffer-readback-v1";' > "$TMPDIR/guard.h"
      for arch in arm64 x86_64; do
        "$CC" -arch "$arch" -mmacosx-version-min=14.0 -Os -fPIC -include "$TMPDIR/guard.h" \
          -c src/miniaudio.c -o "$TMPDIR/$arch.o"
      done
      lipo -create "$TMPDIR"/{arm64,x86_64}.o -output lib/darwin/miniaudio.a
      lipo lib/darwin/miniaudio.a -verify_arch arm64 x86_64
      makeBinaryWrapper ${odin}/bin/odin "$out/bin/odin" --set ODIN_ROOT "$out/share"
    ''
