import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:get/get.dart';

class ForwardedMicrophoneButton extends StatelessWidget {
  final FfiModel model;
  final bool overlay;

  const ForwardedMicrophoneButton(
      {super.key, required this.model, this.overlay = false});

  @override
  Widget build(BuildContext context) => Obx(() {
        final state = model.forwardedMicrophone.value;
        final off = state == ForwardedMicState.off;
        if (overlay && off) return const SizedBox.shrink();
        final label = translate(state.action);
        final icon = switch (state) {
          ForwardedMicState.off => Icons.mic_off,
          ForwardedMicState.pending => Icons.hourglass_top,
          ForwardedMicState.active => Icons.mic,
        };
        if (!overlay) {
          return IconButton(
            tooltip: label,
            icon: Icon(icon),
            color: Colors.white,
            onPressed: () => model.setForwardedMicrophone(off),
          );
        }
        return ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            foregroundColor: Colors.white,
            backgroundColor: state == ForwardedMicState.active
                ? const Color(0xffb3261e)
                : const Color(0xff805500),
            minimumSize: const Size(48, 44),
            shape: const StadiumBorder(),
          ),
          onPressed: () => model.setForwardedMicrophone(false),
          icon: Icon(icon),
          label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        );
      });
}
