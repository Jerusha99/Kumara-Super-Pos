import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

class Navbar extends StatelessWidget {

  const Navbar({
    required this.selectedIndex, required this.onItemSelected, required this.labels, required this.icons, super.key,
  });
  final int selectedIndex;
  final Function(int) onItemSelected;
  final List<String> labels;
  final List<IconData> icons;

  @override
  Widget build(BuildContext context) => BottomNavigationBar(
      currentIndex: selectedIndex,
      onTap: onItemSelected,
      type: BottomNavigationBarType.fixed,
      items: List.generate(
        labels.length,
        (index) => BottomNavigationBarItem(
          icon: Icon(icons[index]),
          label: labels[index],
        ),
      ),
    );
}

class Sidebar extends StatelessWidget {

  const Sidebar({
    required this.selectedIndex, required this.onItemSelected, required this.labels, required this.icons, required this.userName, required this.onLogout, super.key,
  });
  final int selectedIndex;
  final Function(int) onItemSelected;
  final List<String> labels;
  final List<IconData> icons;
  final String userName;
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Drawer(
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          DrawerHeader(
            decoration: BoxDecoration(color: colors.primary),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Randil Grocery',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Text(
                  'Welcome, $userName',
                  style: const TextStyle(color: Colors.white, fontSize: 14),
                ),
              ],
            ),
          ),
          ...List.generate(
            labels.length,
            (index) => ListTile(
              leading: Icon(
                icons[index],
                color: selectedIndex == index
                    ? colors.primary
                    : colors.textSecondary,
              ),
              title: Text(
                labels[index],
                style: TextStyle(
                  color: selectedIndex == index
                      ? colors.primary
                      : colors.textPrimary,
                  fontWeight: selectedIndex == index
                      ? FontWeight.bold
                      : FontWeight.normal,
                ),
              ),
              onTap: () => onItemSelected(index),
              selected: selectedIndex == index,
            ),
          ),
          const Divider(),
          ListTile(
            leading: Icon(Icons.logout, color: colors.danger),
            title: const Text('Logout'),
            onTap: onLogout,
          ),
        ],
      ),
    );
  }
}
