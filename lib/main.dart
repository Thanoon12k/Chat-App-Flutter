import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'core/config.dart';
import 'core/push.dart';
import 'core/theme.dart';
import 'data/models.dart';
import 'data/repo.dart';
import 'screens/auth_screen.dart';
import 'screens/home_screen.dart';
import 'screens/profile_setup_screen.dart';
import 'widgets/common.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeDateFormatting('ar');
  await Supabase.initialize(
    url: AppConfig.supabaseUrl,
    publishableKey: AppConfig.supabaseKey,
  );
  await Push.init();
  runApp(const ChatApp());
}

class ChatApp extends StatelessWidget {
  const ChatApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: AppConfig.appName,
      debugShowCheckedModeBanner: false,
      theme: buildTheme(),
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: const AuthGate(),
    );
  }
}

/// Signed out → login. Signed in without profile → setup. Otherwise → chats.
class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    final auth = Supabase.instance.client.auth;
    return StreamBuilder<AuthState>(
      stream: auth.onAuthStateChange,
      builder: (context, _) {
        final user = auth.currentUser;
        if (user == null) return const AuthScreen();
        return _TermsGate(key: ValueKey(user.id));
      },
    );
  }
}

/// Users must agree to rules before posting to the community (including
/// existing accounts). A refused or unavailable gate fails closed.
class _TermsGate extends StatefulWidget {
  const _TermsGate({super.key});
  @override
  State<_TermsGate> createState() => _TermsGateState();
}

class _TermsGateState extends State<_TermsGate> {
  late Future<bool> _accepted = Repo.i.hasAcceptedTerms();
  bool _agreed = false;
  bool _busy = false;

  Future<void> _accept() async {
    setState(() => _busy = true);
    try {
      await Repo.i.acceptTerms();
      if (mounted) setState(() => _accepted = Repo.i.hasAcceptedTerms());
    } catch (_) {
      if (mounted) toast(context, 'تعذر حفظ الموافقة، أعد المحاولة');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<bool>(
    future: _accepted,
    builder: (context, snap) {
      if (snap.connectionState != ConnectionState.done) {
        return const Scaffold(body: Center(child: CircularProgressIndicator()));
      }
      if (snap.data == true) return const _ProfileGate();
      return Scaffold(
        appBar: AppBar(title: const Text('قواعد مجتمع دردشة')),
        body: SafeArea(child: ListView(padding: const EdgeInsets.all(24), children: [
          const Text('هذا المجتمع للبالغين 18 سنة فأكثر.'),
          const SizedBox(height: 16),
          const Text('نمنع التنمر والتحرش والتهديد والعنف والكراهية والاحتيال والرسائل المزعجة والمحتوى الجنسي واستغلال الأطفال أو الإساءة إليهم جنسياً بأي شكل. لا تنشر معلومات الآخرين أو صورهم دون إذن.'),
          const SizedBox(height: 16),
          const Text('يمكنك الإبلاغ عن المخالفات وحظر المستخدمين. قد تراجع الإدارة البلاغات وتحذف المحتوى المخالف أو توقف الحسابات. لا تشارك معلومات حساسة في المحادثات.'),
          const SizedBox(height: 16),
          if (snap.hasError) FilledButton.tonal(
            onPressed: () => setState(() => _accepted = Repo.i.hasAcceptedTerms()),
            child: const Text('تعذر التحقق، إعادة المحاولة')),
          if (!snap.hasError) ...[
            CheckboxListTile(value: _agreed, onChanged: (v) => setState(() => _agreed = v ?? false),
              title: const Text('أنا بالغ وأوافق على قواعد المجتمع')),
            FilledButton(onPressed: _agreed && !_busy ? _accept : null, child: const Text('أوافق وأتابع')),
          ],
          TextButton(onPressed: () => _deleteRequest(context), child: const Text('طلب حذف الحساب والبيانات')),
          TextButton(onPressed: Repo.i.signOut, child: const Text('تسجيل الخروج')),
        ])),
      );
    },
  );
}

class _ProfileGate extends StatefulWidget {
  const _ProfileGate();

  @override
  State<_ProfileGate> createState() => _ProfileGateState();
}

class _ProfileGateState extends State<_ProfileGate> {
  late Future<Profile?> _profile = _check();

  Future<Profile?> _check() => Repo.i.myProfile();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Profile?>(
      future: _profile,
      builder: (context, snap) {
        if (snap.hasError) {
          return Scaffold(
            body: Center(
              child: FilledButton.tonal(
                onPressed: () => setState(() => _profile = _check()),
                child: const Text('تعذر الاتصال — إعادة المحاولة'),
              ),
            ),
          );
        }
        if (snap.connectionState != ConnectionState.done) {
          return const Scaffold(
              body: Center(child: CircularProgressIndicator()));
        }
        final me = snap.data;
        if (me == null) {
          return ProfileSetupScreen(
            onDone: () => setState(() => _profile = _check()),
          );
        }
        if (me.banned) return const _BannedScreen();
        return const HomeScreen();
      },
    );
  }
}

class _BannedScreen extends StatelessWidget {
  const _BannedScreen();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: EmptyState(
        icon: Icons.block_rounded,
        title: 'تم إيقاف حسابك',
        subtitle: 'تواصل مع إدارة التطبيق لمزيد من المعلومات.',
        action: Column(mainAxisSize: MainAxisSize.min, children: [
          TextButton(onPressed: () => _deleteRequest(context), child: const Text('طلب حذف الحساب والبيانات')),
          FilledButton.tonal(onPressed: Repo.i.signOut, child: const Text('تسجيل الخروج')),
        ]),
      ),
    );
  }
}


// Deletion requests remain available to users who decline terms or are banned.
Future<void> _deleteRequest(BuildContext context) async {
  final confirmed = await showDialog<bool>(context: context, builder: (d) => AlertDialog(
    title: const Text('طلب حذف الحساب والبيانات'),
    content: const Text('إرسال طلب حذف حسابك والبيانات المرتبطة إلى الإدارة. سيُوقف نشر محتوى جديد من حسابك أثناء المعالجة. الطلب ليس حذفاً فورياً.'),
    actions: [TextButton(onPressed: () => Navigator.pop(d,false), child: const Text('إلغاء')),
      FilledButton(onPressed: () => Navigator.pop(d,true), child: const Text('إرسال الطلب'))],
  ));
  if (confirmed != true || !context.mounted) return;
  try {
    await Repo.i.requestDeletion();
    if (context.mounted) toast(context, 'تم استلام طلب الحذف للمراجعة');
  } catch (_) {
    if (context.mounted) toast(context, 'تعذر إرسال الطلب. حاول مرة أخرى');
  }
}
