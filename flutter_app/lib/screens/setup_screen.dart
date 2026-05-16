import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../app_state.dart';

class SetupScreen extends StatefulWidget {
  const SetupScreen({super.key});
  @override
  State<SetupScreen> createState() => _SetupScreenState();
}

class _SetupScreenState extends State<SetupScreen> {
  final _urlCtrl  = TextEditingController(text: 'http://');
  final _nameCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _tryRestore();
  }

  Future<void> _tryRestore() async {
    final state = context.read<AppState>();
    if (await state.tryRestoreSession()) {
      setState(() {
        _urlCtrl.text  = state.serverUrl;
        _nameCtrl.text = state.agentName;
        _codeCtrl.text = state.missionCode;
      });
    }
  }

  Future<void> _start() async {
    final url  = _urlCtrl.text.trim();
    final name = _nameCtrl.text.trim();
    final code = _codeCtrl.text.trim().toUpperCase();
    if (url.isEmpty || name.isEmpty || code.isEmpty) {
      setState(() => _error = 'All fields are required');
      return;
    }
    setState(() { _loading = true; _error = null; });
    final err = await context.read<AppState>().startMission(
      url: url, code: code, name: name,
    );
    if (!mounted) return;
    setState(() { _loading = false; _error = err; });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0d1117),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Logo / title
                const Icon(Icons.my_location, color: Color(0xFF58a6ff), size: 48),
                const SizedBox(height: 12),
                const Text(
                  'FIELD MONITOR',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Color(0xFF58a6ff),
                    fontSize: 22,
                    fontWeight: FontWeight.w900,
                    letterSpacing: 4,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  'Agent App',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Color(0xFF8b949e), fontSize: 13),
                ),
                const SizedBox(height: 40),

                _field(
                  controller: _urlCtrl,
                  label: 'Server URL',
                  hint: 'http://YOUR_IP:8000',
                  keyboard: TextInputType.url,
                ),
                const SizedBox(height: 16),
                _field(
                  controller: _nameCtrl,
                  label: 'Your callsign / name',
                  hint: 'e.g. Bravo-2',
                ),
                const SizedBox(height: 16),
                _field(
                  controller: _codeCtrl,
                  label: 'Mission code',
                  hint: 'e.g. ALPHA-1',
                  caps: TextCapitalization.characters,
                  onChanged: (v) => _codeCtrl.value = _codeCtrl.value.copyWith(
                    text: v.toUpperCase(),
                    selection: TextSelection.collapsed(offset: v.length),
                  ),
                ),
                const SizedBox(height: 24),

                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      _error!,
                      style: const TextStyle(color: Color(0xFFf85149), fontSize: 13),
                      textAlign: TextAlign.center,
                    ),
                  ),

                SizedBox(
                  height: 48,
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF238636),
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    onPressed: _loading ? null : _start,
                    child: _loading
                        ? const SizedBox(
                            width: 20, height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                          )
                        : const Text('JOIN MISSION', style: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 1.5)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    required String hint,
    TextInputType keyboard = TextInputType.text,
    TextCapitalization caps = TextCapitalization.none,
    ValueChanged<String>? onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(color: Color(0xFF8b949e), fontSize: 12, fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        TextField(
          controller: controller,
          keyboardType: keyboard,
          textCapitalization: caps,
          onChanged: onChanged,
          style: const TextStyle(color: Color(0xFFc9d1d9)),
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: const TextStyle(color: Color(0xFF484f58)),
            filled: true,
            fillColor: const Color(0xFF21262d),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFF30363d)),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFF30363d)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: Color(0xFF58a6ff)),
            ),
            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          ),
        ),
      ],
    );
  }
}
